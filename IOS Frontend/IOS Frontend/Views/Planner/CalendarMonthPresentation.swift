import Foundation

/// Presentation-only arithmetic, never recurrence materialization or progress.
nonisolated enum CalendarMonthPresentation {
    static let previewLimit = 2

    /// An empty filtered or incomplete snapshot is not evidence of a free day.
    static func canShowFreeDay(hasHiddenCalendars: Bool, filtered: Bool,
                               loading: Bool, readFailed: Bool) -> Bool {
        !hasHiddenCalendars && !filtered && !loading && !readFailed
    }

    static func days(in month: Date, calendar: Calendar = .current) -> [Date] {
        guard let interval = calendar.dateInterval(of: .month, for: month),
              let count = calendar.range(of: .day, in: .month, for: month)?.count else { return [] }
        let leading = (calendar.component(.weekday, from: interval.start) - calendar.firstWeekday + 7) % 7
        let numberOfDays = ((leading + count + 6) / 7) * 7
        guard let start = calendar.date(byAdding: .day, value: -leading, to: interval.start) else { return [] }
        return (0..<numberOfDays).compactMap { calendar.date(byAdding: .day, value: $0, to: start) }
    }

    static func weekdayOrder(firstWeekday: Int) -> [Int] {
        let first = (1...7).contains(firstWeekday) ? firstWeekday : 1
        return (0..<7).map { (first - 1 + $0) % 7 + 1 }
    }

    static func previews<Item>(_ items: [Item], time: (Item) -> String?) -> [Item] {
        Array(PlannerAgendaOrder.ordered(items, time: time).prefix(previewLimit))
    }

    /// Shared month reads return bounded previews plus an authoritative total.
    static func overflow(ownCount: Int, sharedTotal: Int, shown: Int) -> Int {
        max(0, max(0, ownCount) + max(0, sharedTotal) - max(0, shown))
    }
}

/// Keep the API's literal wall clock for grouping. Only claim a relative
/// time when the scheduled clock agrees with the device on this date.
nonisolated enum CalendarAgendaTiming: Equatable {
    case anytime, scheduled, earlier, happening, later(Int)

    static func classify(time: String?, duration: Int?, timezone: String?, day: Date,
                         now: Date, calendar: Calendar = .current) -> Self {
        guard let hour = PlannerHourAgenda.hour(from: time), let time,
              let minute = Int(time.dropFirst(3).prefix(2)) else { return .anytime }
        guard calendar.isDate(day, inSameDayAs: now),
              let start = slot(hour: hour, minute: minute, day: day, calendar: calendar) else { return .scheduled }
        if let timezone, !timezone.isEmpty {
            guard let source = TimeZone(identifier: timezone),
                  source.secondsFromGMT(for: start) == calendar.timeZone.secondsFromGMT(for: start)
            else { return .scheduled }
        }
        let delta = start.timeIntervalSince(now)
        if delta > 0 { return .later(Int(ceil(delta / 60))) }
        return -delta < Double(max(1, duration ?? 1)) * 60 ? .happening : .earlier
    }

    /// A missing spring-forward hour must not silently create an event an hour later.
    static func slot(hour: Int, minute: Int = 0, day: Date, calendar: Calendar = .current) -> Date? {
        guard (0..<24).contains(hour), (0..<60).contains(minute),
              let start = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day, matchingPolicy: .strict),
              calendar.isDate(start, inSameDayAs: day) else { return nil }
        return start
    }
}
