import Foundation
import Observation
import RepbaseAPI

private enum CalendarSharingFailure: Error {
    case notConnected
}

/// Display-only sharing state. Never feeds PlannerStore, Home goals or reminders.
@Observable @MainActor
final class CalendarSharingStore {
    // A receipt is never a shared calendar row. Only the filtered read endpoints
    // can supply titles, dates for the grid, totals and selectable detail plans.
    struct Destination: Equatable {
        let ownerID: Int
        let planID: String
        let day: String
    }

    enum ResponseNotice: Equatable {
        case accepted(Destination)
        case declined
        case unavailable
        case retry(id: Int, accept: Bool)
    }

    private(set) var notice: ResponseNotice?
    private(set) var respondingID: Int?
    private(set) var destination: Destination?
    private var repository: CalendarSharingAPIRepository?
    private var generation = UUID()
    private var readID = UUID()
    private var lastMonth = Date()
    private var lastDay = Date()
    private(set) var connectionRevision = UUID()
    private(set) var lastLoadedDay: String?
    var isConnected: Bool { repository != nil }
    private(set) var monthDays: [SharedCalendarMonthDay] = []
    private(set) var dayItems: [SharedCalendarPlan] = []
    private(set) var invitations: [CalendarShareInvitation] = []
    private(set) var errorMessage: String?
    private(set) var isLoading = false
    private(set) var isSupported = false
    private(set) var isSaving = false
    private(set) var people: [CalendarSharePerson] = []
    var showsOwn = true
    private(set) var hiddenOwnerIDs: Set<Int> = []

    var pendingInvitations: [CalendarShareInvitation] { invitations.filter(\.isPending) }
    func isVisible(_ ownerID: Int) -> Bool { !hiddenOwnerIDs.contains(ownerID) }
    func toggle(_ ownerID: Int) {
        guard people.contains(where: { $0.id == ownerID }) else { return }
        if hiddenOwnerIDs.contains(ownerID) { hiddenOwnerIDs.remove(ownerID) }
        else { hiddenOwnerIDs.insert(ownerID) }
        #if DEBUG
        // The disconnected preview has no server to reload its sample rows.
        if repository == nil { return }
        #endif
        // A hidden preview can also be in the unreturned overflow. Drop the
        // whole projection synchronously until the server recounts the range.
        readID = UUID()
        isLoading = false
        monthDays = []
        dayItems = []
        lastLoadedDay = nil
        destination = nil
    }

    func dismissNotice() { notice = nil }

    func viewAccepted(_ target: Destination) {
        guard notice == .accepted(target), !isLoading, errorMessage == nil,
              people.contains(where: { $0.id == target.ownerID }) else { return }
        if !isVisible(target.ownerID) { toggle(target.ownerID) }
        notice = nil
        destination = target
    }

    func finishNavigation(found: Bool) {
        destination = nil
        if !found { notice = .unavailable }
    }

    func connect(configuration: APIConfiguration, token: String) {
        disconnect()
        do { repository = try CalendarSharingAPIRepository(configuration: configuration, token: token) }
        catch { errorMessage = error.userFacingMessage }
    }

    func disconnect() {
        generation = UUID(); readID = UUID(); repository = nil
        connectionRevision = UUID()
        monthDays = []; dayItems = []; invitations = []; people = []
        errorMessage = nil; isLoading = false; isSaving = false; isSupported = false
        hiddenOwnerIDs = []; showsOwn = true
        lastLoadedDay = nil
        lastMonth = Date(); lastDay = lastMonth
        notice = nil; respondingID = nil; destination = nil
    }

    func refresh(month: Date, day: Date) async {
        guard !Task.isCancelled, let repository else { return }
        lastMonth = month; lastDay = day
        let account = generation, request = UUID()
        readID = request
        isLoading = true; errorMessage = nil
        // Re-check permissions on each refresh instead of presenting stale grants.
        monthDays = []; dayItems = []; invitations = []
        defer { if account == generation, request == readID { isLoading = false } }
        let range = Self.monthWindow(month)
        do {
            let eligibleOwners = try await repository.people()
            guard account == generation, request == readID, !Task.isCancelled else { return }
            var seen = Set<Int>()
            people = eligibleOwners.filter { seen.insert($0.id).inserted }
            let visible = people.filter { isVisible($0.id) }.map(\.id)
            async let monthResult = repository.month(start: range.start, end: range.end, ownerIDs: visible)
            async let dayResult = repository.day(date: PlannerStore.dateString(day), ownerIDs: visible)
            async let inviteResult = repository.invitations()
            let values = try await (monthResult, dayResult, inviteResult)
            guard account == generation, request == readID, !Task.isCancelled else { return }
            let allowed = Set(visible)
            let key = PlannerStore.dateString(day)
            guard Set(values.0.map(\.date)).count == values.0.count,
                  values.0.allSatisfy({ summary in
                      summary.date >= range.start && summary.date <= range.end &&
                      summary.total >= summary.items.count &&
                      summary.items.allSatisfy { $0.date == summary.date && allowed.contains($0.owner.id) }
                  }),
                  values.1.allSatisfy({ $0.date == key && allowed.contains($0.owner.id) })
            else { throw APIServiceError.malformedResponse }
            monthDays = values.0
            var planIDs = Set<String>()
            dayItems = values.1.filter { planIDs.insert($0.id).inserted }
            var inviteIDs = Set<Int>()
            invitations = values.2.filter { $0.isPending && inviteIDs.insert($0.id).inserted }
            switch notice {
            case .accepted(let target):
                if !seen.contains(target.ownerID) ||
                    (target.day == key && allowed.contains(target.ownerID) &&
                     !dayItems.contains(where: { $0.id == target.planID && $0.owner.id == target.ownerID })) {
                    notice = .unavailable
                }
            case .retry(let id, _) where !inviteIDs.contains(id):
                notice = .unavailable
            default: break
            }
            lastLoadedDay = PlannerStore.dateString(day)
            isSupported = true
        } catch {
            guard account == generation, request == readID, !Task.isCancelled else { return }
            lastLoadedDay = PlannerStore.dateString(day)
            people = []
            if let failure = error as? RepbaseAPIHTTPError, [401, 403].contains(failure.statusCode) {
                notice = nil
                destination = nil
                isSupported = false
            }
            if let failure = error as? RepbaseAPIHTTPError, failure.statusCode == 404 {
                isSupported = false
                errorMessage = String(localized: "Calendar sharing needs the updated backend.", bundle: .app, locale: .app)
            } else {
                errorMessage = error.userFacingMessage ?? String(localized: "Invitations could not be loaded.", bundle: .app, locale: .app)
            }
        }
    }

    func followers(search: String, page: Int? = nil) async throws -> CalendarFollowerPage {
        guard let repository else { throw CalendarSharingFailure.notConnected }
        let account = generation
        let result = try await repository.followers(search: search, page: page)
        guard account == generation, !Task.isCancelled else { throw CancellationError() }
        return result
    }

    func refreshCurrent() async { await refresh(month: lastMonth, day: lastDay) }

    func sent(for entryID: Int) async throws -> [CalendarShareInvitation] {
        guard let repository else { throw CalendarSharingFailure.notConnected }
        let account = generation
        let values = try await repository.sent(entryID: entryID)
        guard account == generation, !Task.isCancelled else { throw CancellationError() }
        isSupported = true
        return values
    }

    func invite(entryID: Int, recipients: [Int], scope: CalendarShareScope, reinvite: Bool = false) async throws {
        guard let repository else { throw CalendarSharingFailure.notConnected }
        let account = generation
        try await repository.invite(entryID: entryID, recipients: recipients, scope: scope, reinvite: reinvite)
        guard account == generation, !Task.isCancelled else { throw CancellationError() }
    }

    func respond(_ invitation: CalendarShareInvitation, accept: Bool, revision: UUID) async {
        guard revision == connectionRevision, let repository, !isSaving, !isLoading,
              invitation.isPending, invitations.contains(invitation),
              !accept || invitation.canAccept else { return }
        let account = generation
        isSaving = true; respondingID = invitation.id; notice = nil
        defer {
            if account == generation { isSaving = false; respondingID = nil }
        }
        do {
            try await repository.respond(id: invitation.id, accept: accept)
            guard account == generation else { return }
            if accept, let plan = invitation.item {
                notice = .accepted(Destination(ownerID: plan.owner.id, planID: plan.id, day: plan.date))
            } else {
                notice = .declined
            }
        } catch {
            guard account == generation else { return }
            let status = (error as? RepbaseAPIHTTPError)?.statusCode
            if error is CalendarShareRequestFailure || [401, 403, 404, 409, 410].contains(status ?? 0) {
                notice = .unavailable
            } else {
                // A transport failure can be retried only from a current card.
                notice = isLoading || invitations.contains(invitation)
                    ? .retry(id: invitation.id, accept: accept) : .unavailable
                return
            }
        }
        // Invalidate even a concurrent foreground read begun before the POST.
        // A failed read after success offers a GET retry, never another POST.
        invitations.removeAll { $0.id == invitation.id }
        await refreshCurrent()
    }

    func revoke(_ shareID: Int) async throws {
        guard let repository else { throw CalendarSharingFailure.notConnected }
        let account = generation
        try await repository.revoke(id: shareID)
        guard account == generation, !Task.isCancelled else { throw CancellationError() }
    }

    func makePrivate(entryID: Int, scope: CalendarShareScope) async throws {
        guard let repository else { throw CalendarSharingFailure.notConnected }
        let account = generation
        try await repository.makePrivate(entryID: entryID, scope: scope)
        guard account == generation, !Task.isCancelled else { throw CancellationError() }
    }

    private static func monthWindow(_ date: Date) -> (start: String, end: String) {
        let calendar = Calendar.current
        let first = calendar.dateInterval(of: .month, for: date)?.start ?? date
        let start = calendar.dateInterval(of: .weekOfYear, for: first)?.start ?? first
        let end = calendar.date(byAdding: .day, value: 41, to: start) ?? start
        return (PlannerStore.dateString(start), PlannerStore.dateString(end))
    }
}

#if DEBUG
extension CalendarSharingStore {
    /// Illustrative people and limited projections for native screenshot QA.
    /// No repository, credentials, photos, private planner fields or persistence
    /// are attached. Refresh/respond return at their existing repository guard.
    static var preview: CalendarSharingStore {
        let store = CalendarSharingStore()
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let day = PlannerStore.dateString(today)
        let viewer = CalendarSharePerson(id: 900, username: "preview_you",
            displayName: "Alex Morgan", profilePhotoURL: nil)
        let maya = CalendarSharePerson(id: 901, username: "preview_maya",
            displayName: "Maya Chen", profilePhotoURL: nil)
        let jordan = CalendarSharePerson(id: 902, username: "preview_jordan",
            displayName: "Jordan Lee", profilePhotoURL: nil)
        let elena = CalendarSharePerson(id: 903, username: "preview_elena",
            displayName: "Elena Rivera", profilePhotoURL: nil)

        func plan(owner: CalendarSharePerson, on date: Date, title: String, time: String,
                  color: PlannerItemColor, complete: Bool = false) -> SharedCalendarPlan {
            let key = PlannerStore.dateString(date)
            return SharedCalendarPlan(id: "preview:\(owner.id):\(key)", shareID: owner.id,
                owner: owner, kind: "event", title: title, category: "health", color: color,
                schedulingTimezone: "America/Chicago", date: key, time: time,
                durationMinutes: 45, isComplete: complete, isRecurring: true)
        }

        let mayaToday = plan(owner: maya, on: today, title: "Easy run", time: "11:00:00", color: .lavender)
        let jordanToday = plan(owner: jordan, on: today, title: "Swim", time: "12:00:00", color: .teal)
        var monthDays: [SharedCalendarMonthDay] = []
        if let month = calendar.dateInterval(of: .month, for: today),
           let count = calendar.range(of: .day, in: .month, for: today)?.count {
            for offset in 0..<count {
                guard let date = calendar.date(byAdding: .day, value: offset, to: month.start) else { continue }
                let key = PlannerStore.dateString(date)
                if key == day {
                    monthDays.append(SharedCalendarMonthDay(date: key, total: 2, items: [mayaToday, jordanToday]))
                } else if calendar.component(.day, from: date).isMultiple(of: 3) {
                    let item = plan(owner: maya, on: date, title: "Easy run", time: "11:00:00", color: .lavender)
                    monthDays.append(SharedCalendarMonthDay(date: key, total: 1, items: [item]))
                } else if calendar.component(.day, from: date).isMultiple(of: 5) {
                    let item = plan(owner: jordan, on: date, title: "Swim", time: "12:00:00", color: .teal)
                    monthDays.append(SharedCalendarMonthDay(date: key, total: 1, items: [item]))
                }
            }
        }
        let invitationDay = calendar.date(byAdding: .day, value: 3, to: today) ?? today
        let proposed = plan(owner: elena, on: invitationDay, title: "Weekend hike",
                            time: "09:00:00", color: .sage)
        store.people = [maya, jordan]
        store.monthDays = monthDays
        store.dayItems = [mayaToday, jordanToday]
        store.invitations = [CalendarShareInvitation(id: 904, owner: elena, recipient: viewer,
            scope: "occurrence", status: "pending", startsOn: proposed.date, item: proposed)]
        store.lastMonth = today
        store.lastDay = today
        store.lastLoadedDay = day
        store.isSupported = true
        return store
    }
}
#endif
