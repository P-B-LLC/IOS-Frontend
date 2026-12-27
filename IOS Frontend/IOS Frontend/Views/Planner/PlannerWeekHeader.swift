import SwiftUI

/// Navigate the same selected date and month used by the signed-in planner.
struct PlannerWeekHeader: View {
    @Environment(PlannerStore.self) private var store
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var monthOpen: Bool
    let showsOwn: Bool
    let shared: [CalendarMonthItem]
    let sharedCounts: [String: Int]
    let clearedDate: String?
    let completionPulse: Bool

    var body: some View {
        let day = store.selectedDate
        let today = Calendar.current.isDateInToday(day)
        let layout = textSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading))
                                                  : AnyLayout(HStackLayout(spacing: 4))
        VStack(spacing: 12) {
            layout {
                VStack(alignment: .leading, spacing: 2) {
                    if today {
                        Text("Today").font(.community(.title2, weight: .bold))
                        Text(day.formatted(.dateTime.weekday(.wide).month(.wide).day().locale(.app)))
                    } else {
                        Text(day.formatted(.dateTime.month(.wide).day().locale(.app)))
                            .font(.community(.title2, weight: .bold))
                        Text(day.formatted(.dateTime.weekday(.wide).year().locale(.app)))
                    }
                }
                .font(.community(.footnote))
                .accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
                if !textSize.isAccessibilitySize { Spacer(minLength: 0) }
                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { monthOpen.toggle() }
                } label: {
                    if monthOpen { Text("Week view") } else { Text("Month view") }
                }
                .buttonStyle(CalendarAgendaButton())
                .accessibilityIdentifier("planner.toggleMonth")
            }
            if !monthOpen {
                let days = PlannerCalendarPolicy.week(containing: day)
                if textSize >= .xxLarge {
                    VStack(spacing: 0) {
                        ForEach(days, id: \.self) { date in dayButton(date, expanded: true) }
                    }
                } else {
                    HStack(spacing: 0) {
                        ForEach(days, id: \.self) { date in dayButton(date, expanded: false) }
                    }
                    .simultaneousGesture(weekSwipe)
                }
            }
        }
        .foregroundStyle(CalendarAgendaStyle.ink)
        .padding(.horizontal, 20).padding(.top, 6).padding(.bottom, 16)
        .background(CalendarAgendaStyle.peach)
    }

    @Environment(\.layoutDirection) private var direction

    private var weekSwipe: some Gesture {
        DragGesture(minimumDistance: 28).onEnded { value in
            let dx = value.translation.width
            guard abs(dx) > max(44, 1.5 * abs(value.translation.height)) else { return }
            let forward = (dx < 0) == (direction == .leftToRight)
            if let day = PlannerCalendarPolicy.movingWeeks(forward ? 1 : -1, from: store.selectedDate) {
                store.select(day)
            }
        }
    }

    private func dayButton(_ date: Date, expanded: Bool) -> some View {
        let key = PlannerStore.dateString(date)
        let selected = Calendar.current.isDate(date, inSameDayAs: store.selectedDate)
        let own = showsOwn ? store.entries(on: date) : []
        let others = shared.filter { $0.date == key }
        let count = own.count + (sharedCounts[key] ?? others.count)
        let previews = CalendarMonthPresentation.previews(own.map { CalendarMonthItem.own($0) } + others, time: { $0.time })
        let layout = expanded ? AnyLayout(HStackLayout()) : AnyLayout(VStackLayout(spacing: 2))
        return Button { store.select(date) } label: {
            layout {
                if expanded {
                    Text(date.formatted(.dateTime.weekday(.wide).month(.abbreviated).day().locale(.app)))
                        .font(.community(.body))
                    Spacer()
                    if count > 0 { Text(count, format: .number.locale(.app)) }
                } else {
                    Text(date.formatted(.dateTime.weekday(.abbreviated).locale(.app)))
                        .font(.community(.caption2, weight: .medium)).lineLimit(1).minimumScaleFactor(0.65)
                    Text(date.formatted(.dateTime.day().locale(.app)))
                        .font(.community(.headline, weight: .bold))
                    HStack(spacing: 3) {
                        if showsOwn && clearedDate == key {
                            Image(systemName: "checkmark").font(.system(size: 10, weight: .bold))
                                .symbolEffect(.bounce, options: .nonRepeating, value: reduceMotion ? false : completionPulse)
                        } else {
                            ForEach(previews) { item in
                                Circle().fill(selected ? Color.black : item.color).frame(width: 5, height: 5)
                            }
                        }
                    }.frame(height: 9)
                }
            }
            .padding(.horizontal, expanded ? 10 : 0)
            .frame(maxWidth: .infinity, minHeight: expanded ? 48 : 62)
            .foregroundStyle(selected ? Color.black : CalendarAgendaStyle.ink)
            .background(selected ? CalendarAgendaStyle.orange : Color.clear, in: RoundedRectangle(cornerRadius: 15))
            .overlay {
                if !selected && Calendar.current.isDateInToday(date) {
                    RoundedRectangle(cornerRadius: 15).strokeBorder(CalendarAgendaStyle.subtle)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(date.formatted(.dateTime.weekday(.wide).month(.wide).day().year().locale(.app))))
        .accessibilityValue(Text(previews.map(\.accessibilityTitle).joined(separator: ", ")))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("planner.week.\(key)")
    }
}
