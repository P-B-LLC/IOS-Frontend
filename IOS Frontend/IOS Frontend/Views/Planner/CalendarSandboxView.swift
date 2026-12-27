#if DEBUG
import SwiftUI

enum CalendarSandboxStyle {
    static let ink = Color.repbaseDynamic(light: 0x292422, dark: 0xFFF4EC)
    static let subtle = Color.repbaseDynamic(light: 0x704A39, dark: 0xE6BDA7)
    static let peach = Color.repbaseDynamic(light: 0xF8DFC9, dark: 0x38271F)
    static let soft = Color.repbaseDynamic(light: 0xFFF2E9, dark: 0x402D23)
    static let canvas = Color(.systemBackground)
    static let orange = Color(hex: 0xFF681E)
    static let violet = Color.repbaseDynamic(light: 0x62488F, dark: 0xDCC7FF)
    static let lilac = Color.repbaseDynamic(light: 0xF0EAF8, dark: 0x30283F)
}

struct CalendarSandboxButton: ButtonStyle {
    var primary = false
    var soft = false
    var fill = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.community(.footnote, weight: .medium))
            .multilineTextAlignment(.center)
            .foregroundStyle(primary ? CalendarSandboxStyle.canvas : CalendarSandboxStyle.ink)
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .frame(maxWidth: fill ? .infinity : nil, minHeight: 44)
            .background(primary ? CalendarSandboxStyle.ink :
                        (soft ? CalendarSandboxStyle.soft : CalendarSandboxStyle.canvas),
                        in: RoundedRectangle(cornerRadius: 14))
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.72 : 1)
    }
}

struct CalendarSandboxView: View {
    typealias Clock = CalendarSandboxClock
    typealias Style = CalendarSandboxStyle
    @Environment(CalendarSandboxStore.self) private var store
    @Environment(\.scenePhase) private var phase
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        @Bindable var store = store
        GeometryReader { geometry in
            let wide = geometry.size.width >= 740 && !type.isAccessibilitySize
            let rows = store.rows
            HStack(alignment: .top, spacing: 0) {
                if wide {
                    ScrollView { CalendarSandboxDates(rows: rows) }
                        .frame(width: min(420, geometry.size.width * 0.47))
                        .background(Style.peach.ignoresSafeArea())
                }
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(spacing: 0) {
                            if !wide { CalendarSandboxDates(rows: rows) }
                            CalendarSandboxAgenda(rows: rows)
                                .padding(.horizontal, 20).padding(.top, 14).padding(.bottom, 32)
                        }
                    }
                    .refreshable { await store.google.pull() }
                    .onChange(of: store.focusID) { _, id in
                        if let id { proxy.scrollTo(id, anchor: .center) }
                    }
                }
            }
        }
        .background(Style.canvas.ignoresSafeArea())
        .foregroundStyle(Style.ink)
        .toolbar(.hidden, for: .navigationBar)
        .onChange(of: phase) { _, value in
            if value == .active { store.google.refresh() }
        }
        .sheet(item: $store.sheet) { route in
            switch route {
            case .editor(let plan):
                CalendarSandboxEditor(plan: plan)
            case .details(let id):
                CalendarSandboxDetails(id: id)
            case .settings:
                NavigationStack { CalendarSandboxSettings() }
            case .inbox:
                NavigationStack {
                    ScrollView {
                        VStack(spacing: 16) {
                            ForEach(store.pending) { CalendarSandboxInvite(invitation: $0) }
                        }.padding()
                    }
                    .navigationTitle("Invitations")
                    .toolbar { Button("Done") { store.sheet = nil } }
                }
            case .slots:
                CalendarSandboxSlots()
            }
        }
    }
}

private struct CalendarSandboxDates: View {
    typealias Clock = CalendarSandboxClock
    typealias Style = CalendarSandboxStyle
    @Environment(CalendarSandboxStore.self) private var store
    @Environment(\.dynamicTypeSize) private var type
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let rows: [CalendarSandboxRow]

    private var dates: [Date] {
        if store.monthOpen {
            return CalendarMonthPresentation.days(in: store.day, calendar: Clock.calendar)
        }
        let first = Clock.calendar.dateInterval(of: .weekOfYear, for: store.day)?.start ?? store.day
        return (0..<7).map { Clock.adding($0, to: first) }
    }

    var body: some View {
        let days = dates
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                if store.today {
                    Text("Rytivo").font(.community(size: 18, weight: .bold))
                } else {
                    Button("Today") { store.select(Clock.today); store.monthOpen = false }
                        .buttonStyle(CalendarSandboxButton())
                        .keyboardShortcut("t", modifiers: .command)
                        .accessibilityIdentifier("lab.today")
                }
                Spacer(minLength: 0)
                if (store.monthOpen || !store.today) && type <= .large { arrows }
                Button("Calendars") { store.sheet = .settings }
                    .buttonStyle(CalendarSandboxButton())
                    .accessibilityIdentifier("lab.calendars")
            }
            let layout = type.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading))
                                                  : AnyLayout(HStackLayout())
            layout {
                VStack(alignment: .leading, spacing: 2) {
                    if store.today {
                        Text("Today").font(.community(size: 24, weight: .bold))
                    } else {
                        Text(Clock.display(store.day, "MMMMd")).font(.community(size: 24, weight: .bold))
                    }
                    Text(Clock.display(store.day, store.today ? "EEEEMMMMd" : "EEEEy"))
                        .font(.community(.footnote))
                }.accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
                if !type.isAccessibilitySize { Spacer(minLength: 0) }
                Button(store.monthOpen ? "Week view" : "Month view") {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { store.monthOpen.toggle() }
                }
                .buttonStyle(CalendarSandboxButton())
                .accessibilityIdentifier("lab.toggleMonth")
            }
            if type > .large { arrows }
            if type >= .xxLarge {
                accessibleDates(days)
            } else {
                grid(days)
            }
        }
        .padding(.horizontal, 20).padding(.top, 4).padding(.bottom, 16)
        .background(Style.peach.ignoresSafeArea(edges: .top))
    }

    private var arrows: some View {
        HStack(spacing: 0) {
            Button { move(-1) } label: { Image(systemName: "chevron.backward").frame(width: 44, height: 44) }
                .accessibilityLabel(store.monthOpen ? "Previous month" : "Previous week")
                .accessibilityIdentifier("lab.previous")
            Button { move(1) } label: { Image(systemName: "chevron.forward").frame(width: 44, height: 44) }
                .accessibilityLabel(store.monthOpen ? "Next month" : "Next week")
                .accessibilityIdentifier("lab.next")
        }.buttonStyle(.plain)
    }

    private func move(_ amount: Int) {
        let unit: Calendar.Component = store.monthOpen ? .month : .weekOfYear
        if let next = Clock.calendar.date(byAdding: unit, value: amount, to: store.day) { store.select(next) }
    }

    private func grid(_ days: [Date]) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 0), spacing: 0), count: 7),
                  spacing: store.monthOpen ? 4 : 0) {
            if store.monthOpen {
                ForEach(days.prefix(7), id: \.self) { date in
                    Text(Clock.display(date, "EEEEE")).font(.community(.caption))
                        .foregroundStyle(Style.subtle).accessibilityHidden(true)
                }
            }
            ForEach(days, id: \.self) { date in
                if store.monthOpen && !Clock.calendar.isDate(date, equalTo: store.day, toGranularity: .month) {
                    Color.clear.frame(height: 44)
                } else {
                    cell(date)
                }
            }
        }
        .simultaneousGesture(DragGesture(minimumDistance: 34).onEnded { value in
            if abs(value.translation.width) > abs(value.translation.height) * 1.5 {
                move(value.translation.width < 0 ? 1 : -1)
            }
        })
    }

    private func cell(_ date: Date) -> some View {
        let selected = date == store.day
        let count = rows.filter { $0.overlaps(date) }.count
        let shown = min(CalendarMonthPresentation.previewLimit, count)
        let ink = selected ? Color(hex: 0x241A13) : Style.ink
        return Button { store.select(date); store.monthOpen = false } label: {
            VStack(spacing: 2) {
                if !store.monthOpen {
                    Text(Clock.display(date, "EEE")).font(.community(.caption2, weight: .semibold))
                        .lineLimit(1).minimumScaleFactor(0.7)
                }
                Text(Clock.display(date, "d"))
                    .font(.community(size: store.monthOpen ? 14 : 18, weight: .semibold))
                    .underline(!selected && date == Clock.today)
                HStack(spacing: 2) {
                    ForEach(0..<(store.monthOpen ? shown : min(count, 1)), id: \.self) { _ in
                        Circle().fill(ink).frame(width: 4, height: 4)
                    }
                    if store.monthOpen && count > shown {
                        Text("+\(count - shown)").font(.community(.caption2, weight: .semibold))
                            .lineLimit(1).minimumScaleFactor(0.75)
                    }
                }.frame(height: store.monthOpen ? 13 : 6)
            }
            .foregroundStyle(ink)
            .frame(maxWidth: .infinity, minHeight: store.monthOpen ? 44 : 62)
            .background(selected ? Style.orange : .clear, in: RoundedRectangle(cornerRadius: 15))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Clock.display(date, "EEEEyMMMMd"))
        .accessibilityValue("\(count) items")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("lab.day.\(Clock.calendar.component(.day, from: date))")
    }

    private func accessibleDates(_ dates: [Date]) -> some View {
        ScrollViewReader { reader in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    ForEach(dates, id: \.self) { date in
                        if !store.monthOpen || Clock.calendar.isDate(date, equalTo: store.day, toGranularity: .month) {
                            cell(date).frame(minWidth: 92).id(date)
                        }
                    }
                }
            }
            .onChange(of: store.day, initial: true) { _, date in reader.scrollTo(date, anchor: .center) }
            .onChange(of: store.monthOpen) { reader.scrollTo(store.day, anchor: .center) }
        }
    }
}
#endif
