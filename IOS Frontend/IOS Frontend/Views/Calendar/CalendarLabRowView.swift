#if DEBUG && RYTIVO_CALENDAR_LAB
import SwiftUI

struct CalendarLabRowView: View {
    let time: String
    let period: String
    let title: String
    let detail: String
    let highlight: String
    let source: String
    let onOpen: () -> Void

    @Environment(\.dynamicTypeSize) private var size
    private var tint: Color {
        switch source {
        case "Workout": .green
        case "Shared": .purple
        default: .orange
        }
    }

    var body: some View {
        Button(action: onOpen) {
            let layout = size.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                : AnyLayout(HStackLayout(spacing: 12))
            layout {
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: time).font(.headline).monospacedDigit()
                    if !period.isEmpty { Text(verbatim: period).font(.caption.bold()).foregroundStyle(.secondary) }
                }
                .frame(minWidth: 58, alignment: .leading)
                if !size.isAccessibilitySize { Capsule().fill(tint).frame(width: 4, height: 44) }
                VStack(alignment: .leading, spacing: 3) {
                    if !highlight.isEmpty {
                        Text(verbatim: highlight.uppercased()).font(.caption.bold())
                    }
                    Text(verbatim: title).font(.headline)
                    Text(verbatim: detail).font(.subheadline).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            .fixedSize(horizontal: false, vertical: true)
            .multilineTextAlignment(.leading)
            .padding(12)
            .frame(maxWidth: .infinity, minHeight: 76, alignment: .leading)
            .background(highlight.isEmpty ? Color.clear : Color.orange.opacity(0.13), in: RoundedRectangle(cornerRadius: 16))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
    }
}
#endif
