#if DEBUG && RYTIVO_CALENDAR_LAB
import Foundation

enum CalendarSandboxClock {
    static let zone = TimeZone(identifier: "America/Chicago")!
    static let calendar: Calendar = {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = zone
        value.firstWeekday = 2
        return value
    }()
    static let now = calendar.date(from: DateComponents(year: 2027, month: 1, day: 13, hour: 13, minute: 25))!
    static let today = calendar.startOfDay(for: now)

    static func adding(_ days: Int, to date: Date = today) -> Date {
        calendar.date(byAdding: .day, value: days, to: date) ?? date
    }

    static func at(_ hour: Int, _ minute: Int = 0, on day: Date = today) -> Date {
        calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day) ?? day
    }

    static func display(_ date: Date, _ template: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = .app
        formatter.calendar = calendar
        formatter.timeZone = zone
        formatter.setLocalizedDateFormatFromTemplate(template)
        return formatter.string(from: date)
    }

    static func time(_ date: Date) -> String { display(date, "jm") }

    static func range(_ start: Date, _ end: Date) -> String {
        let formatter = DateIntervalFormatter()
        formatter.locale = .app
        formatter.calendar = calendar
        formatter.timeZone = zone
        formatter.dateTemplate = calendar.isDate(start, inSameDayAs: end) ? "jm" : "MMMdjm"
        return formatter.string(from: start, to: end)
    }

    static func duration(_ minutes: Int) -> String {
        var calendar = Self.calendar
        calendar.locale = .app
        let formatter = DateComponentsFormatter()
        formatter.calendar = calendar
        formatter.allowedUnits = [.hour, .minute]
        formatter.unitsStyle = minutes.isMultiple(of: 60) ? .full : .short
        return formatter.string(from: TimeInterval(minutes * 60)) ?? "\(minutes)"
    }
}

/// Only this type can be saved, completed or invited to. Local UUIDs have no
/// relationship to the integer IDs used by the production share repository.
struct CalendarSandboxPlan: Identifiable {
    enum Kind { case task, workout, event }
    var id = UUID()
    var kind: Kind
    var title = ""
    var start: Date
    var duration = 30
    var untimed = false
    var repeatDays = 0
    var series = UUID()
    var notes = ""
    var color: PlannerItemColor?
    var completed = false

    var row: CalendarSandboxRow {
        let date = untimed ? CalendarSandboxClock.calendar.startOfDay(for: start) : start
        return CalendarSandboxRow(id: "own:\(id)", title: title, start: date,
                                  end: untimed ? CalendarSandboxClock.adding(1, to: date)
                                      : date.addingTimeInterval(TimeInterval(duration * 60)),
                                  source: .own(id, kind), untimed: untimed, completed: completed, color: color)
    }
}

/// Display-only projection. No attendees, notes, provider URL or credentials.
struct CalendarSandboxRow: Identifiable {
    enum Source {
        case own(UUID, CalendarSandboxPlan.Kind)
        case google
        case shared(String)
    }
    let id: String
    var title: String
    var start: Date
    var end: Date
    let source: Source
    var untimed = false
    var completed = false
    var color: PlannerItemColor?

    var sourceName: String {
        switch source {
        case .google: return "Google"
        case .shared(let owner): return owner
        case .own(_, .workout): return String(localized: "Workout", bundle: .app, locale: .app)
        case .own(_, .task): return String(localized: "Personal", bundle: .app, locale: .app)
        case .own(_, .event): return "Rytivo"
        }
    }

    var flexible: Bool {
        if case .own(_, .task) = source { return untimed }
        return false
    }

    var detail: String {
        let minutes = Int(end.timeIntervalSince(start) / 60)
        return untimed ? sourceName : "\(sourceName)  ·  \(CalendarSandboxClock.duration(minutes))"
    }

    var highlight: String {
        let minutes = Int(start.timeIntervalSince(CalendarSandboxClock.now) / 60)
        if minutes <= 0 { return String(localized: "Now", bundle: .app, locale: .app) }
        return String(localized: "Up next  ·  in \(minutes) min", bundle: .app, locale: .app)
    }

    func overlaps(_ day: Date) -> Bool {
        let midnight = CalendarSandboxClock.calendar.startOfDay(for: day)
        return start < CalendarSandboxClock.adding(1, to: midnight) && end > midnight
    }
}

struct CalendarSandboxInvitation: Identifiable {
    let id: String
    let owner: String
    let title: String
    let start: Date
    var repeats = false

    var rows: [CalendarSandboxRow] {
        (0..<(repeats ? 8 : 1)).map { index in
            let date = CalendarSandboxClock.adding(index * 7, to: start)
            return CalendarSandboxRow(id: "shared:\(id):\(index)", title: title, start: date,
                                      end: date.addingTimeInterval(45 * 60), source: .shared(owner))
        }
    }
}
#endif
