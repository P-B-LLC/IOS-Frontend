import SwiftUI

/// A view of the current planner snapshot. Never create local copies of
/// someone else's plan in the editable collection, even when IDs coincide.
struct PlannerAccountAgenda: View {
    @Environment(PlannerStore.self) private var store
    @Environment(\.dynamicTypeSize) private var type
    let day: Date
    let now: Date
    let entries: [PlannerEntry]
    let shared: [CalendarMonthItem]
    let next: () -> CalendarMonthItem?
    let offerEmptyState: Bool
    let invitation: AnyView?
    @Binding var earlierOpen: Bool
    let onEdit: (PlannerEntry) -> Void
    let onOpenWorkout: (Weekday) -> Void
    let onSelectShared: ((CalendarMonthItem) -> Void)?
    var googleItems: [GoogleCalendarProjection] = []
    var onSelectGoogle: ((GoogleCalendarProjection.Key) -> Void)? = nil

    private struct Row: Identifiable {
        let item: CalendarMonthItem
        let own: PlannerEntry?
        let timing: CalendarAgendaTiming
        var provider: GoogleCalendarProjection? = nil
        var id: String { item.id }
        var untimed: Bool { timing == .anytime }
        var upcoming: Bool {
            guard !item.isComplete else { return false }
            if case .later = timing { return true }
            return false
        }
    }

    private func row(_ item: CalendarMonthItem, own: PlannerEntry? = nil) -> Row {
        let timing = CalendarAgendaTiming.classify(time: item.time, duration: item.durationMinutes,
                                                    timezone: item.schedulingTimezone, day: day, now: now)
        return Row(item: item, own: own, timing: timing)
    }

    var body: some View {
        let providerRows = googleItems.map {
            Row(item: $0.item, own: nil, timing: $0.timing(day: day, now: now), provider: $0)
        }
        let rows = entries.map { row(.own($0), own: $0) } + shared.map { row($0) } + providerRows
        let earlier = PlannerAgendaOrder.ordered(rows.filter { $0.timing == .earlier }, time: { $0.item.time })
        let timed = PlannerAgendaOrder.ordered(rows.filter { !$0.untimed && $0.timing != .earlier }, time: { $0.item.time })
        let focus = timed.first { $0.timing == .happening && !$0.item.isComplete } ?? timed.first(where: \.upcoming)
        VStack(alignment: .leading, spacing: 10) {
            if !earlier.isEmpty {
                DisclosureGroup(isExpanded: $earlierOpen) {
                    ForEach(earlier) { item in scheduled(item, highlighted: false) }
                } label: {
                    HStack {
                        Text("Earlier today")
                        Text(earlier.count, format: .number.locale(.app)).monospacedDigit()
                    }
                    .font(.community(.footnote, weight: .semibold))
                    .frame(minHeight: 44)
                }
                .tint(CalendarAgendaStyle.subtle)
                .accessibilityIdentifier("planner.earlier")
            }
            untimedGroup("All day", rows: rows.filter { $0.untimed && $0.item.isEvent })
            ForEach(timed.prefix(2)) { item in scheduled(item, highlighted: item.id == focus?.id) }
            if offerEmptyState && rows.count == earlier.count {
                if rows.isEmpty { Text("Your day is open.").font(.community(.title2, weight: .bold)) }
                if let next = next(), let date = PlannerWorkoutCompletion.day(from: next.date) {
                    nextButton(next, date: date)
                }
            }
            invitation
            ForEach(timed.dropFirst(2)) { item in scheduled(item, highlighted: item.id == focus?.id) }
            untimedGroup("Anytime", rows: rows.filter { $0.untimed && !$0.item.isEvent })
        }
        .foregroundStyle(CalendarAgendaStyle.ink)
    }

    private func nextButton(_ item: CalendarMonthItem, date: Date) -> some View {
        Button { store.select(date) } label: {
            VStack(spacing: 4) {
                HStack(spacing: 5) {
                    Text("Next")
                    Text(date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().locale(.app)))
                }
                .font(.community(.footnote, weight: .semibold))
                Text(item.accessibilityTitle).font(.community(.body, weight: .semibold))
                if let time = PlannerDuration.minutesPastMidnight(item.time) {
                    Text(PlannerDuration.clockText(minutesPastMidnight: time)).font(.community(.footnote))
                }
            }
            .padding(12).frame(maxWidth: .infinity, minHeight: 44)
            .background(CalendarAgendaStyle.soft, in: RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(RepbaseTactilePressStyle())
        .accessibilityIdentifier("planner.nextDay")
    }

    @ViewBuilder
    private func untimedGroup(_ label: LocalizedStringKey, rows: [Row]) -> some View {
        if !rows.isEmpty {
            Text(label).font(.community(.footnote, weight: .semibold))
                .foregroundStyle(CalendarAgendaStyle.subtle)
                .accessibilityAddTraits(.isHeader)
            ForEach(rows) { item in content(item).id(item.id) }
        }
    }

    private func scheduled(_ row: Row, highlighted: Bool) -> some View {
        let layout = type.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
                                              : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            if row.provider?.continues == true {
                Text("Continues")
                    .font(.community(.footnote, weight: .semibold))
                    .frame(width: type.isAccessibilitySize ? nil : 64, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let time = PlannerDuration.minutesPastMidnight(row.item.time) {
                Text(PlannerDuration.clockText(minutesPastMidnight: time))
                    .font(.community(.subheadline, weight: .semibold)).monospacedDigit()
                    .frame(width: type.isAccessibilitySize ? nil : 64, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 0) {
                if highlighted {
                    HStack(spacing: 4) {
                        if case let .later(minutes) = row.timing {
                            Text("Up next")
                            Text("·")
                            Text(PlannerDuration.label(minutes))
                        } else { Text("Now") }
                    }
                    .font(.community(.caption, weight: .bold))
                    .foregroundStyle(PlannerStyle.accentText)
                    .padding(.leading, 12)
                }
                content(row)
            }
            .overlay(alignment: .leading) {
                Capsule().fill(row.item.color).frame(width: 4).padding(.vertical, 4).allowsHitTesting(false)
            }
        }
        .padding(.leading, 10).padding(.vertical, 8)
        .background(highlighted ? CalendarAgendaStyle.soft : Color.clear, in: RoundedRectangle(cornerRadius: 16))
        .id(row.id)
    }

    @ViewBuilder
    private func content(_ row: Row) -> some View {
        if let entry = row.own {
            PlannerEntryRow(entry: entry, onEdit: { onEdit(entry) }, onOpenWorkout: onOpenWorkout, inAgenda: true)
        } else if let provider = row.provider {
            CalendarGoogleItemRow(projection: provider, onSelect: onSelectGoogle, inAgenda: true)
        } else {
            CalendarSharedItemRow(item: row.item, onSelect: onSelectShared, inAgenda: true)
        }
    }
}
