import SwiftUI

/// Keeps log history and day navigation out of the media composer. Changes
/// are committed only by choosing a row, never by browsing another date.
struct PostAttachmentPicker: View {
    @Environment(WorkoutStore.self) private var workoutStore
    @Environment(FoodTrackingStore.self) private var foodStore
    @Environment(PlannerStore.self) private var plannerStore

    let source: PostSource
    let selectedID: String?
    let onCancel: () -> Void
    let onChoose: (PostCandidate) -> Void

    @State private var selectedDay = Date()
    @State private var didChooseOpeningDay = false
    @State private var loadError: String?
    @State private var reload = 0
    private let theme = HomeTimeOfDay.current

    private var title: LocalizedStringKey {
        switch source {
        case .workout: "Choose a workout"
        case .meal: "Choose a meal"
        case .planner: "Choose a calendar entry"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button(action: onCancel) {
                    Image(systemName: "xmark").frame(width: 44, height: 44)
                        .background(theme.selectorSurface, in: Circle())
                }
                .accessibilityLabel("Cancel")
                Text(title).font(.community(.headline, weight: .bold))
                Spacer(minLength: 0)
            }
            .buttonStyle(.plain)
            .padding(16)
            ScrollView {
                candidateSection(timeOfDay: theme)
                    .padding(.horizontal, RepbaseDesign.pageInset)
                    .padding(.bottom, 24)
            }
        }
        .homeTimeScreen(theme)
        .task(id: reload) {
            if source == .workout {
                loadError = nil
                loadError = await workoutStore.loadPostableSessions()
            }
            chooseOpeningDayIfNeeded()
        }
        .task(id: weekDays.first) {
            guard source == .meal, let first = weekDays.first, let last = weekDays.last else { return }
            await foodStore.ensureMonth(first)
            if !Task.isCancelled && !Calendar.current.isDate(first, equalTo: last, toGranularity: .month) {
                await foodStore.ensureMonth(last)
            }
            if !Task.isCancelled { chooseOpeningDayIfNeeded() }
        }
    }

    private func candidateSection(timeOfDay: HomeTimeOfDay) -> some View {
        let all = allCandidates
        let rows = usesDayPicker ? all.filter { item in
            guard let day = item.day else { return false }
            return Calendar.current.isDate(day, inSameDayAs: selectedDay)
        } : all
        let days = Set(all.compactMap { $0.day.map { Calendar.current.startOfDay(for: $0) } })
        return VStack(alignment: .leading, spacing: 13) {
            if usesDayPicker {
                daySelector(timeOfDay: timeOfDay, days: days)
            }
            if let loadError {
                Text(loadError).font(.community(.subheadline))
                Button("Try again") { reload += 1 }
                    .frame(minHeight: 44)
            }
            if (source == .workout && workoutStore.isLoadingPostableSessions) ||
                (source == .meal && foodStore.isLoadingMonth && rows.isEmpty) {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 26)
            } else if rows.isEmpty {
                if loadError == nil { emptyRow(timeOfDay: timeOfDay) }
            } else {
                EditorialRuleGroup {
                    ForEach(rows) { candidate in
                        candidateRow(
                            candidate,
                            timeOfDay: timeOfDay,
                            isLast: candidate.id == rows.last?.id
                        )
                    }
                }
            }
        }
    }

    private func candidateRow(
        _ candidate: PostCandidate,
        timeOfDay: HomeTimeOfDay,
        isLast: Bool
    ) -> some View {
        let isSelected = selectedID == candidate.id
        return Button {
            onChoose(candidate)
        } label: {
            EditorialRuleRow(showsDivider: !isLast) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(candidate.title)
                        .font(.community(.subheadline, weight: .semibold))
                        .foregroundStyle(timeOfDay.canvasPrimaryText)
                        .multilineTextAlignment(.leading)
                    Text(candidate.subtitle)
                        .font(.community(.caption))
                        .foregroundStyle(timeOfDay.canvasSecondaryText)
                }
                Spacer(minLength: 8)
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.community(size: 18))
                    .foregroundStyle(
                        isSelected
                            ? timeOfDay.accent
                            : timeOfDay.canvasSecondaryText.opacity(0.38)
                    )
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    /// Opens on the newest day with something on it.
    ///
    /// Runs once, and only after the candidates have arrived — the workout
    /// list is fetched, so on first appearance it is empty and choosing then
    /// would always land on today.
    private func chooseOpeningDayIfNeeded() {
        guard usesDayPicker, !didChooseOpeningDay else { return }
        let days = allCandidates.compactMap(\.day)
        let today = Date()
        guard let newest = days.filter({ $0 <= today }).max() ?? days.min() else { return }
        didChooseOpeningDay = true
        selectedDay = newest
    }

    private func emptyRow(timeOfDay: HomeTimeOfDay) -> some View {
        Text(dayIsEmptyMessage ?? source.emptyMessage)
            .font(.community(.subheadline))
            .foregroundStyle(timeOfDay.canvasSecondaryText)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 22)
    }

    // MARK: - What there is to post

    /// Everything postable of this kind, before the day filter.
    private var allCandidates: [PostCandidate] {
        switch source {
        case .workout: workoutCandidates
        case .meal: mealCandidates
        case .planner: plannerCandidates
        }
    }

    private var usesDayPicker: Bool { source != .planner }

    /// Distinguishes "nothing on this day" from "nothing at all", which the
    /// source's own message cannot: with a day picker on screen, "you have no
    /// finished workouts" is wrong for someone who simply picked Tuesday.
    private var dayIsEmptyMessage: String? {
        guard usesDayPicker, !allCandidates.isEmpty else { return nil }
        let day = selectedDay.formatted(.dateTime.weekday(.wide).month(.abbreviated).day().locale(.app))
        return String(localized: "Nothing recorded on \(day). Pick another day above.", bundle: .app, locale: .app)
    }

    /// The seven days of the week `selectedDay` falls in, in the user's own
    /// first-weekday order.
    private var weekDays: [Date] {
        let calendar = Calendar.current
        guard let week = calendar.dateInterval(of: .weekOfYear, for: selectedDay) else {
            return []
        }
        return (0..<7).compactMap {
            calendar.date(byAdding: .day, value: $0, to: week.start)
        }
    }

    private func changeWeek(by weeks: Int) {
        guard let moved = Calendar.current.date(
            byAdding: .weekOfYear,
            value: weeks,
            to: selectedDay
        ) else { return }
        didChooseOpeningDay = true
        selectedDay = moved
    }

    /// A week of days, with a dot under the ones that have anything to post.
    private func daySelector(timeOfDay: HomeTimeOfDay, days: Set<Date>) -> some View {
        VStack(spacing: 10) {
            HStack {
                Button {
                    changeWeek(by: -1)
                } label: {
                    Image(systemName: "chevron.backward").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Previous week")

                Spacer()

                Text(selectedDay.formatted(.dateTime.month(.abbreviated).day().year().locale(.app)))
                    .font(.community(.subheadline, weight: .semibold))

                Spacer()

                Button {
                    changeWeek(by: 1)
                } label: {
                    Image(systemName: "chevron.forward").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Next week")
            }

            HStack(spacing: 0) {
                ForEach(weekDays, id: \.self) { day in
                    let isSelected = Calendar.current.isDate(day, inSameDayAs: selectedDay)
                    Button {
                        didChooseOpeningDay = true
                        selectedDay = day
                    } label: {
                        VStack(spacing: 5) {
                            Text(day.formatted(.dateTime.weekday(.narrow).locale(.app)))
                                .font(.community(.caption2, weight: .semibold))
                                .foregroundStyle(timeOfDay.secondaryText)
                            Text(day.formatted(.dateTime.day().locale(.app)))
                                .font(.community(.caption, weight: .bold).monospacedDigit())
                                .foregroundStyle(
                                    isSelected ? RepbasePalette.cream : timeOfDay.primaryText
                                )
                                .frame(width: 30, height: 28)
                                .background(
                                    isSelected ? timeOfDay.accent : Color.clear,
                                    in: Capsule()
                                )
                            // Says where there is anything worth opening, so
                            // the empty days are not tapped one by one.
                            Circle()
                                .fill(timeOfDay.accent)
                                .frame(width: 5, height: 5)
                                .opacity(days.contains(Calendar.current.startOfDay(for: day)) && !isSelected ? 1 : 0)
                        }
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(day.formatted(Date.FormatStyle(date: .complete, time: .omitted).locale(.app)))
                    .accessibilityValue(days.contains(Calendar.current.startOfDay(for: day)) ? "Has entries" : "Nothing recorded")
                    .accessibilityAddTraits(isSelected ? [.isSelected] : [])
                }
            }
        }
        .padding(12)
        .repbaseCard(contentPadding: 2, cornerRadius: RepbaseDesign.cardRadius)
    }

    /// `YYYY-MM-DD` back into a date, in the device's own calendar.
    private static func day(fromKey key: String) -> Date? {
        let parts = key.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return Calendar.current.date(
            from: DateComponents(year: parts[0], month: parts[1], day: parts[2])
        )
    }

    private var workoutCandidates: [PostCandidate] {
        workoutStore.postableSessions
            // Sessions that recorded nothing are not posts. Starting a day and
            // stopping leaves a finished session behind, which is why the same
            // workout appeared six times over: every abandoned start was
            // offered as something to share.
            .filter(\.recordedSomething)
            .map { session in
                PostCandidate(
                    kind: .workout,
                    sourceID: session.sessionID,
                    title: session.workoutName,
                    subtitle: Self.sessionSubtitle(session),
                    day: session.performedAt
                )
            }
    }

    private var mealCandidates: [PostCandidate] {
        foodStore.days
            .sorted { $0.key > $1.key }
            .flatMap { day -> [PostCandidate] in
                day.value.compactMap { meal -> PostCandidate? in
                    // An empty slot is a meal not eaten yet. Offering it would
                    // post a name and nothing else.
                    guard let serverID = meal.serverID, !meal.entries.isEmpty else {
                        return nil
                    }
                    let calories = meal.totalNutrition.calories.nutritionText
                    return PostCandidate(
                        kind: .meal,
                        sourceID: serverID,
                        title: meal.name,
                        subtitle: "\(PostDateText.label(forKey: day.key)) · \(calories) kcal",
                        day: Self.day(fromKey: day.key)
                    )
                }
            }
    }

    private var plannerCandidates: [PostCandidate] {
        plannerStore.entriesByDate
            .sorted { $0.key > $1.key }
            .flatMap { day -> [PostCandidate] in
                day.value.compactMap { entry -> PostCandidate? in
                    // A draft that never reached the server has no id to post.
                    guard let serverID = entry.serverID else { return nil }
                    return PostCandidate(
                        kind: .planner,
                        sourceID: serverID,
                        title: entry.title,
                        subtitle: Self.plannerSubtitle(entry, dayKey: day.key)
                    )
                }
            }
    }

    /// What a row says about itself under its name.
    ///
    /// The date alone was not enough. Four Morning Runs recorded on one
    /// evening drew as four identical rows -- same name, same "Aug 19", no way
    /// to tell which was which or that none of them held anything. The reason
    /// was that the two distinguishing details were both conditional: distance
    /// only when above zero, duration only from a minute up. A session short
    /// enough to be a mistake failed both tests and so said nothing at all,
    /// which is precisely when saying something matters.
    ///
    /// The time is unconditional now, because it is the one thing two sessions
    /// on the same day never share, and the duration prints however brief it
    /// is. Eight seconds reads as eight seconds rather than as a blank.
    private static func sessionSubtitle(_ session: PostableSession) -> String {
        var parts = [PostDateText.label(for: session.performedAt)]
        parts.append(session.performedAt.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(.app)))

        if let distance = session.routeDistanceKilometers, distance > 0 {
            parts.append(String(format: "%.1f km", distance))
        }
        if let seconds = session.durationSeconds, seconds > 0 {
            parts.append(Self.durationText(seconds))
        }
        if session.loggedSetCount > 0 {
            parts.append(
                session.loggedSetCount == 1
                    ? String(localized: "1 set", bundle: .app, locale: .app)
                    : String(localized: "\(session.loggedSetCount) sets", bundle: .app, locale: .app)
            )
        }
        return parts.joined(separator: " · ")
    }

    private static func durationText(_ seconds: Double) -> String {
        let whole = Int(seconds.rounded())
        if whole < 60 { return String(localized: "\(whole) sec", bundle: .app, locale: .app) }
        let minutes = whole / 60
        if minutes < 60 { return String(localized: "\(minutes) min", bundle: .app, locale: .app) }
        return String(localized: "\(minutes / 60)h \(minutes % 60)m", bundle: .app, locale: .app, comment: "A duration in hours and minutes, abbreviated")
    }

    private static func plannerSubtitle(
        _ entry: PlannerEntry,
        dayKey: String
    ) -> String {
        var parts = [PostDateText.label(forKey: dayKey)]
        if let time = entry.displayTime { parts.append(time) }
        parts.append(entry.kind.title)
        if entry.isComplete { parts.append(String(localized: "Done", bundle: .app, locale: .app, comment: "A calendar entry that has been completed")) }
        return parts.joined(separator: " · ")
    }
}

/// Dates for the picker's rows.
///
/// A day key is a literal `YYYY-MM-DD`, so it is read and written back in the
/// current calendar rather than UTC: parsed as midnight elsewhere, a date can
/// come out a day early on screen.
private enum PostDateText {
    private static let dayParser: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    static func label(forKey key: String) -> String {
        guard let date = dayParser.date(from: key) else { return key }
        return label(for: date)
    }

    static func label(for date: Date) -> String {
        date.formatted(.dateTime.month(.abbreviated).day().locale(.app))
    }
}
