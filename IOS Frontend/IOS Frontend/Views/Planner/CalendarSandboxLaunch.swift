#if DEBUG && RYTIVO_CALENDAR_LAB
import Foundation
import SwiftUI

/// Decide before constructing the ordinary App, its stores or session tasks.
@main
enum CalendarSandboxLaunch {
    static let enabled = ProcessInfo.processInfo.arguments.contains("-RYTIVOCalendarLab")

    @MainActor static func main() {
        if enabled {
            CalendarSandboxApp.main()
        } else {
            IOS_FrontendApp.main()
        }
    }
}

private struct CalendarSandboxApp: App {
    init() {
        RepbaseTypography.configureUIKitAppearance()
    }

    var body: some Scene {
        WindowGroup { CalendarSandboxRoot() }
    }
}

private struct CalendarSandboxRoot: View {
    @State private var store = CalendarSandboxStore()

    var body: some View {
        NavigationStack { CalendarWorkspaceView() }
            .environment(store)
            .environment(\.calendar, CalendarSandboxClock.calendar)
            .environment(\.timeZone, CalendarSandboxClock.zone)
            .font(.community(.body))
            .tint(RepbaseTactileDesign.accentText)
            .appLanguage()
    }
}

/// Build the old tab only on request. None of these stores is connected.
struct CalendarSandboxOriginal: View {
    @Environment(\.dismiss) private var dismiss
    @State private var planner = PlannerStore.preview
    @State private var sharing = CalendarSharingStore.preview
    @State private var workouts = WorkoutStore()
    @State private var cycle = CycleStore.preview
    @State private var social = SocialStore()
    @State private var gear = GearStore()

    var body: some View {
        NavigationStack { CalendarWorkspaceView(originalOnly: true) }
            .environment(planner)
            .environment(sharing)
            .environment(workouts)
            .environment(cycle)
            .environment(social)
            .environment(gear)
            .environment(\.calendar, Calendar.current)
            .environment(\.timeZone, TimeZone.current)
            .safeAreaInset(edge: .top) {
                Button("Back to Calendar Lab") { dismiss() }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(.regularMaterial)
            }
    }
}
#endif
