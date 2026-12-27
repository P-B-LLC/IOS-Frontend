import Foundation
import SwiftUI

/// A display projection, never an editable PlannerEntry. Shared rows cannot
/// enter own completion, reminders, workouts or planner writes.
struct CalendarMonthItem: Identifiable {
    let id: String
    var sharedID: String? = nil
    let title: String
    let date: String
    var time: String? = nil
    var isComplete = false
    let color: Color
    var ownerLabel: String? = nil
    var durationMinutes: Int? = nil
    var schedulingTimezone: String? = nil
    var category: PlannerCategory? = nil
    var isEvent = false
    var isGoogle = false

    static func own(_ entry: PlannerEntry) -> CalendarMonthItem {
        CalendarMonthItem(id: "own:" + (entry.serverID.map(String.init) ?? entry.id.uuidString),
                          title: entry.title, date: entry.date, time: entry.time,
                          isComplete: entry.isComplete, color: entry.displayColor,
                          durationMinutes: entry.durationMinutes, schedulingTimezone: entry.schedulingTimezone,
                          category: entry.category, isEvent: entry.kind == .event)
    }

    var compactTitle: String {
        if isGoogle { return "G · " + title }
        guard let ownerLabel, !ownerLabel.isEmpty else { return title }
        return String(ownerLabel.prefix(1)) + ": " + title
    }

    var accessibilityTitle: String {
        var parts = [title]
        if isGoogle { parts.append(String(localized: "Google Calendar", bundle: .app, locale: .app)) }
        if let ownerLabel, !ownerLabel.isEmpty { parts.insert(ownerLabel, at: 0) }
        if let schedulingTimezone, !schedulingTimezone.isEmpty { parts.append(schedulingTimezone) }
        return parts.joined(separator: " · ")
    }
}

enum CalendarMonthStyle {
    static let googleColor = Color.repbaseDynamic(light: 0x2359AD, dark: 0x9FC4FF)
    static let surface = RepbaseTactileDesign.surface
    static let ink = RepbaseTactileDesign.ink
    static let secondary = RepbaseTactileDesign.secondaryText
    static let border = RepbaseTactileDesign.border

    /// Approved colors invert to pastels after dark; legacy category tints
    /// also remain readable by resolving the actual fill before choosing ink.
    static func foreground(on color: Color, environment: EnvironmentValues) -> Color {
        let resolved = color.resolve(in: environment)
        func linear(_ channel: Float) -> Double {
            let value = Double(channel)
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        let luminance = 0.2126 * linear(resolved.red) + 0.7152 * linear(resolved.green) + 0.0722 * linear(resolved.blue)
        return luminance > 0.179 ? .black : .white
    }
}

/// No checkbox, steps, editing context menu, or another person's workout link.
struct CalendarSharedItemRow: View {
    let item: CalendarMonthItem
    var onSelect: ((CalendarMonthItem) -> Void)?
    var inAgenda = false

    var body: some View {
        CalendarReadOnlyRow(item: item, inAgenda: inAgenda) { onSelect?(item) }
            .disabled(onSelect == nil)
    }
}

struct CalendarGoogleItemRow: View {
    let projection: GoogleCalendarProjection
    let onSelect: ((GoogleCalendarProjection.Key) -> Void)?
    var inAgenda = false

    var body: some View {
        CalendarReadOnlyRow(item: projection.item, inAgenda: inAgenda, continues: projection.continues) {
            onSelect?(projection.key)
        }
            .disabled(onSelect == nil)
    }
}

private struct CalendarReadOnlyRow: View {
    let item: CalendarMonthItem
    let inAgenda: Bool
    var continues = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if !inAgenda { RoundedRectangle(cornerRadius: 2).fill(item.color).frame(width: 4) }
                Image(systemName: item.isGoogle ? "calendar" : "person.crop.circle")
                    .font(.community(.title3)).foregroundStyle(item.color)
                    .frame(width: 36, height: 44)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title).font(.community(.subheadline, weight: .semibold))
                        .strikethrough(item.isComplete)
                        .foregroundStyle(item.isComplete ? CalendarMonthStyle.secondary : CalendarMonthStyle.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(subtitle).font(.community(.footnote)).foregroundStyle(CalendarMonthStyle.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right").font(.community(.caption))
                    .foregroundStyle(CalendarMonthStyle.secondary).accessibilityHidden(true)
            }
            .padding(.vertical, inAgenda ? 4 : 10).padding(.trailing, 12).padding(.leading, inAgenda ? 6 : 0)
            .frame(minHeight: inAgenda ? 52 : 74)
            .background(inAgenda ? Color.clear : CalendarMonthStyle.surface, in: RoundedRectangle(cornerRadius: 16))
            .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(inAgenda ? Color.clear : CalendarMonthStyle.border, lineWidth: 0.75) }
            .contentShape(RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(RepbaseTactilePressStyle())
        .accessibilityHint("View only")
    }

    private var subtitle: String {
        var parts: [String] = []
        if item.isGoogle { parts.append(String(localized: "Google Calendar", bundle: .app, locale: .app)) }
        if let owner = item.ownerLabel { parts.append(owner) }
        if inAgenda {
            if let minutes = item.durationMinutes { parts.append(PlannerDuration.label(minutes)) }
        } else if continues {
            parts.append(String(localized: "Continues", bundle: .app, locale: .app))
        } else if let minutes = PlannerDuration.minutesPastMidnight(item.time) {
            parts.append(PlannerDuration.clockText(minutesPastMidnight: minutes))
        } else { parts.append(String(localized: "Anytime", bundle: .app, locale: .app)) }
        if let timezone = item.schedulingTimezone, !timezone.isEmpty { parts.append(timezone) }
        parts.append(String(localized: "View only", bundle: .app, locale: .app))
        return parts.joined(separator: " · ")
    }
}

enum CalendarAgendaStyle {
    static let ink = Color.repbaseDynamic(light: 0x292422, dark: 0xFFF4EC)
    static let subtle = Color.repbaseDynamic(light: 0x704A39, dark: 0xE6BDA7)
    static let peach = Color.repbaseDynamic(light: 0xF8DFC9, dark: 0x38271F)
    static let soft = Color.repbaseDynamic(light: 0xFFF2E9, dark: 0x402D23)
    static let canvas = Color(.systemBackground)
    static let orange = Color(hex: 0xFF681E)
    static let violet = Color.repbaseDynamic(light: 0x62488F, dark: 0xDCC7FF)
    static let lilac = Color.repbaseDynamic(light: 0xF0EAF8, dark: 0x30283F)
}

struct CalendarAgendaButton: ButtonStyle {
    var primary = false
    var soft = false
    var fill = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.community(.footnote, weight: .medium))
            .multilineTextAlignment(.center)
            .foregroundStyle(primary ? CalendarAgendaStyle.canvas : CalendarAgendaStyle.ink)
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .frame(maxWidth: fill ? .infinity : nil, minHeight: 44)
            .background(primary ? CalendarAgendaStyle.ink :
                        (soft ? CalendarAgendaStyle.soft : CalendarAgendaStyle.canvas),
                        in: RoundedRectangle(cornerRadius: 14))
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.72 : 1)
    }
}
