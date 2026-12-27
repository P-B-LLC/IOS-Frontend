#if DEBUG && RYTIVO_CALENDAR_LAB
import Foundation
import Observation

@Observable @MainActor
final class CalendarSandboxStore {
    typealias Clock = CalendarSandboxClock

    enum Sheet: Identifiable {
        case settings, inbox, slots, editor(CalendarSandboxPlan), details(String)
        var id: String {
            switch self {
            case .settings: "settings"
            case .inbox: "inbox"
            case .slots: "slots"
            case .editor(let draft): "edit:\(draft.id)"
            case .details(let id): id
            }
        }
    }

    let google = CalendarSandboxGoogle()
    var day = Clock.today
    var monthOpen = false
    var earlierOpen = false
    var showOwn = true
    var showShared = true
    var sheet: Sheet?
    var notice: String?
    var focusID: String?
    private(set) var revealID: String?
    private(set) var plans: [CalendarSandboxPlan] = [
        .init(kind: .workout, title: "Strength training", start: Clock.at(17), duration: 60),
        .init(kind: .task, title: "Pack gym bag", start: Clock.today, untimed: true),
        .init(kind: .event, title: "Coffee with Sam", start: Clock.at(9, on: Clock.adding(-5))),
        .init(kind: .workout, title: "Tempo run", start: Clock.at(7, on: Clock.adding(2)), duration: 45),
        .init(kind: .event, title: "Farmers market", start: Clock.adding(3), untimed: true),
        .init(kind: .event, title: "Book club", start: Clock.at(19, on: Clock.adding(6)), duration: 60),
        .init(kind: .workout, title: "Strength training", start: Clock.at(17, on: Clock.adding(7)), duration: 60),
        .init(kind: .workout, title: "Easy run", start: Clock.at(7, on: Clock.adding(9))),
        .init(kind: .event, title: "Brunch", start: Clock.at(11, on: Clock.adding(11)), duration: 60)
    ]

    private(set) var pending: [CalendarSandboxInvitation] = [
        .init(id: "run", owner: "Maya", title: "Evening run", start: Clock.at(18, 30))
    ]
    private(set) var accepted: [CalendarSandboxInvitation] = []
    private(set) var failedAcceptance: String?
    var failAcceptance = false
    var failSave = false
    var failSend = false
    private(set) var secondMember = false

    /// A fresh, disconnected member. Invalidate the old account's pending
    /// callback before clearing any visible or editable state.
    func switchMember() {
        google.disconnect()
        plans = [.init(kind: .event, title: "Piano lesson", start: Clock.at(16))]
        pending = []
        accepted = []
        failedAcceptance = nil
        grants = [:]
        unsent = [:]
        previouslyInvited = [:]
        failSave = false
        failSend = false
        failAcceptance = false
        showOwn = true
        showShared = true
        monthOpen = false
        secondMember = true
        select(Clock.today)
        notice = String(localized: "Switched to a new sample member", bundle: .app, locale: .app)
        sheet = nil
    }

    var rows: [CalendarSandboxRow] {
        let own = showOwn ? plans.map(\.row) : []
        let shared = showShared ? accepted.flatMap(\.rows) : []
        return (own + shared + google.display).sorted {
            $0.start == $1.start ? $0.id < $1.id : $0.start < $1.start
        }
    }

    var today: Bool { day == Clock.today }

    func select(_ date: Date) {
        day = Clock.calendar.startOfDay(for: date)
        earlierOpen = false
        notice = nil
        revealID = nil
        focusID = nil
        google.selectMonth(day)
    }

    func add(_ kind: CalendarSandboxPlan.Kind, at time: Date? = nil) {
        let defaultTime = Clock.at(today ? 16 : 9, on: day)
        sheet = .editor(.init(kind: kind, start: time ?? defaultTime, untimed: kind == .task))
    }

    func open(_ row: CalendarSandboxRow) {
        switch row.source {
        case .own(let id, _):
            if let plan = plans.first(where: { $0.id == id }) { sheet = .editor(plan) }
        case .shared, .google:
            sheet = .details(row.id)
        }
    }

    func toggleTask(_ id: UUID) {
        guard let index = plans.firstIndex(where: { $0.id == id && $0.kind == .task }) else { return }
        plans[index].completed.toggle()
    }

    func respond(_ invitation: CalendarSandboxInvitation, accept: Bool) {
        guard pending.contains(where: { $0.id == invitation.id }) else { return }
        if accept && failAcceptance {
            failAcceptance = false
            failedAcceptance = invitation.id
            return
        }
        failedAcceptance = nil
        pending.removeAll { $0.id == invitation.id }
        sheet = nil
        revealID = nil
        if accept {
            accepted.append(invitation)
            let target = invitation.rows[0]
            if !showShared || !target.overlaps(day) {
                revealID = target.id
            } else {
                focusID = target.id
            }
            notice = showShared ? String(localized: "Added to calendar", bundle: .app, locale: .app)
                : String(localized: "Added. Shared plans are hidden.", bundle: .app, locale: .app)
        } else {
            notice = String(localized: "Invitation declined", bundle: .app, locale: .app)
        }
    }

    func reveal() {
        guard let id = revealID, let row = accepted.flatMap(\.rows).first(where: { $0.id == id }) else { return }
        showShared = true
        select(row.start)
        focusID = id
        sheet = .details(id)
    }

    func removeInvitation(_ id: String) {
        pending.removeAll { $0.id == id }
        accepted.removeAll { $0.id == id }
        failedAcceptance = nil
        revealID = nil
        notice = String(localized: "This invitation is no longer available.", bundle: .app, locale: .app)
    }

    func addInvitation() {
        guard !(pending + accepted).contains(where: { $0.id == "walk" }) else { return }
        pending.append(.init(id: "walk", owner: "Leo", title: "Saturday walk",
                             start: Clock.at(10, on: Clock.adding(3)), repeats: true))
    }

    func busyDay() {
        guard !plans.contains(where: { $0.title == "Studio visit" }) else { return }
        let titles = ["Studio visit", "Long lunch with the design and research teams",
                      "Weekly check-in", "Library visit", "Coffee", "Practice", "Pick up shoes", "Dinner", "Reading"]
        for (index, title) in titles.enumerated() {
            let hours = [9, 13, 14, 14, 15, 16, 18, 19, 21]
            plans.append(.init(kind: .event, title: title, start: Clock.at(hours[index]),
                               duration: index == 1 ? 50 : 30))
        }
        select(Clock.today)
        showOwn = true
    }

    // The picker reuses the production person/scope types and limit without
    // invoking CalendarShareSheet's network-backed follower search.
    let followers = [
        CalendarSharePerson(id: 1, username: "mayac", displayName: "Maya Chen", profilePhotoURL: nil),
        CalendarSharePerson(id: 2, username: "leo", displayName: "Leo Rivera", profilePhotoURL: nil),
        CalendarSharePerson(id: 3, username: "alex", displayName: "Alex Kim", profilePhotoURL: nil)
    ]
    struct Unsent {
        let people: Set<Int>
        let scope: CalendarShareScope
    }
    private(set) var grants: [UUID: Set<Int>] = [:]
    private(set) var unsent: [UUID: Unsent] = [:]
    private var previouslyInvited: [UUID: Set<Int>] = [:]

    /// Recipient previews start from owned plans, never from the merged day,
    /// its availability, month counts, or even the owner's source visibility.
    func recipientRows(_ person: Int) -> [CalendarSandboxRow] {
        plans.filter { grants[$0.id]?.contains(person) == true }.map { plan in
            let own = plan.row
            return CalendarSandboxRow(id: "preview:\(plan.id)", title: own.title, start: own.start,
                                      end: own.end, source: .shared("Rytivo"), untimed: own.untimed,
                                      completed: own.completed)
        }.sorted { $0.start < $1.start }
    }

    func save(_ draft: CalendarSandboxPlan) -> Bool {
        if failSave {
            failSave = false
            return false
        }
        if let index = plans.firstIndex(where: { $0.id == draft.id }) {
            plans[index] = draft
        } else {
            plans.append(draft)
            if draft.repeatDays > 0 {
                // Finite preview; future edits affect one occurrence at a time.
                for count in 1..<8 {
                    var next = draft
                    next.id = UUID()
                    next.start = Clock.adding(count * draft.repeatDays, to: draft.start)
                    plans.append(next)
                }
            }
        }
        showOwn = true
        select(draft.start)
        earlierOpen = today && !draft.untimed && draft.row.end <= Clock.now
        focusID = draft.row.id
        notice = String(localized: "Saved", bundle: .app, locale: .app)
        return true
    }

    func delete(_ id: UUID) {
        plans.removeAll { $0.id == id }
        grants[id] = nil
        unsent[id] = nil
        previouslyInvited[id] = nil
        notice = String(localized: "Removed from calendar", bundle: .app, locale: .app)
    }

    func dismissUnsent(_ id: UUID) {
        unsent[id] = nil
        notice = String(localized: "Saved", bundle: .app, locale: .app)
    }

    private func targets(_ plan: CalendarSandboxPlan, scope: CalendarShareScope) -> [UUID] {
        if scope == .occurrence || plan.repeatDays == 0 { return [plan.id] }
        return plans.filter { $0.series == plan.series && $0.start >= plan.start }.map(\.id)
    }

    func requiresReinvite(_ plan: CalendarSandboxPlan, people: Set<Int>, scope: CalendarShareScope) -> Bool {
        targets(plan, scope: scope).contains { id in
            let revoked = (previouslyInvited[id] ?? []).subtracting(grants[id] ?? [])
            return !revoked.isDisjoint(with: people)
        }
    }

    /// Resolve only a saved, owned local occurrence. Each simulated delivery
    /// contains a plan reference and a follower ID. No agenda projection enters.
    func send(_ id: UUID, to people: Set<Int>, scope: CalendarShareScope, reinvite: Bool) -> Bool {
        guard let plan = plans.first(where: { $0.id == id }),
              people.count <= 20, people.isSubset(of: Set(followers.map(\.id))),
              reinvite || !requiresReinvite(plan, people: people, scope: scope) else { return false }
        var deliver = people.subtracting(grants[id] ?? [])
        unsent[id] = nil
        if failSend, let failed = deliver.max() {
            failSend = false
            deliver.remove(failed)
            unsent[id] = Unsent(people: [failed], scope: scope)
        }
        for target in targets(plan, scope: scope) {
            grants[target, default: []].formUnion(deliver)
            previouslyInvited[target, default: []].formUnion(deliver)
        }
        notice = unsent[id] == nil ? String(localized: "Invitations sent", bundle: .app, locale: .app)
            : String(localized: "Saved. Some invitations weren’t sent.", bundle: .app, locale: .app)
        return unsent[id] == nil
    }

    func revoke(_ plan: CalendarSandboxPlan, person: Int? = nil, scope: CalendarShareScope = .occurrence) {
        for id in targets(plan, scope: scope) {
            if let person { grants[id]?.remove(person) } else { grants[id] = nil }
            unsent[id] = nil
        }
    }
}
#endif
