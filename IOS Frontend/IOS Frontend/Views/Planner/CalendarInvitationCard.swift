import SwiftUI

extension CalendarShareInvitation {
    @MainActor var canAccept: Bool {
        guard isPending, let item, item.shareID == id, item.owner.id == owner.id,
              CalendarShareScope(rawValue: scope) != nil,
              let date = PlannerWorkoutCompletion.day(from: item.date) else { return false }
        return PlannerStore.dateString(date) == item.date
    }
}

/// Keep the owner's literal calendar day and wall clock together with their zone.
struct CalendarInvitationTime: View {
    let plan: SharedCalendarPlan

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let date = PlannerWorkoutCompletion.day(from: plan.date) {
                Text(date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().year().locale(.app)))
            } else {
                Text(plan.date)
            }
            if let minutes = PlannerDuration.minutesPastMidnight(plan.time) {
                Text([PlannerDuration.clockText(minutesPastMidnight: minutes), plan.schedulingTimezone]
                    .filter { !$0.isEmpty }.joined(separator: " · "))
            } else {
                Text("Anytime")
            }
        }
        .font(.community(.footnote))
        .accessibilityElement(children: .combine)
    }
}

struct CalendarInvitationCard: View {
    @Environment(CalendarSharingStore.self) private var sharing
    @Environment(\.dynamicTypeSize) private var type
    let invitation: CalendarShareInvitation
    var count = 1
    var openInbox: (() -> Void)? = nil

    private var retryAnswer: Bool? {
        if case .retry(let id, let accept) = sharing.notice, id == invitation.id { return accept }
        return nil
    }

    var body: some View {
        let revision = sharing.connectionRevision
        let layout = type.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 6))
                                              : AnyLayout(HStackLayout(spacing: 10))
        VStack(alignment: .leading, spacing: 7) {
            Label(invitation.owner.name, systemImage: "envelope")
                .font(.community(.subheadline, weight: .semibold))
                .foregroundStyle(CalendarAgendaStyle.violet)
            if invitation.canAccept, let plan = invitation.item {
                Text(plan.title).font(.community(.headline, weight: .bold))
                    .fixedSize(horizontal: false, vertical: true)
                CalendarInvitationTime(plan: plan)
            } else {
                Text("This invitation is no longer available.")
            }
            if let scope = CalendarShareScope(rawValue: invitation.scope) {
                Text(scope.title).font(.community(.caption, weight: .semibold))
            }
            if retryAnswer != nil {
                Text("Couldn’t send your response. Try again.")
                    .font(.community(.footnote, weight: .semibold))
            }
            if sharing.respondingID == invitation.id {
                ProgressView("Saving…").frame(minHeight: 44)
            } else {
                layout {
                    if invitation.canAccept {
                        Button {
                            Task { await sharing.respond(invitation, accept: true, revision: revision) }
                        } label: {
                            Text(retryAnswer == true ? "Retry" : "Add to calendar")
                                .frame(maxWidth: .infinity, minHeight: 34)
                        }
                        .buttonStyle(CalendarAgendaButton(primary: true, fill: true))
                        .accessibilityIdentifier("calendar.accept.\(invitation.id)")
                    }
                    Button {
                        Task { await sharing.respond(invitation, accept: false, revision: revision) }
                    } label: {
                        Text(retryAnswer == false ? "Retry decline" : "Decline")
                            .frame(maxWidth: .infinity, minHeight: 34)
                    }
                    .buttonStyle(CalendarAgendaButton(fill: true))
                    .accessibilityIdentifier("calendar.decline.\(invitation.id)")
                }
                .font(.community(.subheadline, weight: .semibold))
                .disabled(sharing.isSaving || sharing.isLoading || !sharing.isConnected)
            }
            if count > 1, let openInbox {
                Button(action: openInbox) {
                    Text("\(count) incoming invitations").frame(minHeight: 44)
                }
                .font(.community(.footnote, weight: .semibold))
                .accessibilityIdentifier("calendar.allInvitations")
            }
        }
        .foregroundStyle(CalendarAgendaStyle.ink)
        .tint(CalendarAgendaStyle.violet)
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(CalendarAgendaStyle.lilac, in: RoundedRectangle(cornerRadius: 20))
        .accessibilityElement(children: .contain)
    }
}

struct CalendarSharingReadError: View {
    @Environment(CalendarSharingStore.self) private var sharing

    var body: some View {
        if let message = sharing.errorMessage {
            VStack(alignment: .leading, spacing: 4) {
                Label(message, systemImage: "exclamationmark.triangle")
                Button("Retry") { Task { await sharing.refreshCurrent() } }
                    .frame(minHeight: 44)
                    .disabled(sharing.isLoading)
            }
            .font(.community(.footnote))
        }
    }
}

struct CalendarInvitationFeedback: View {
    @Environment(CalendarSharingStore.self) private var sharing

    var body: some View {
        CalendarSharingReadError()
        if let notice = sharing.notice, !sharing.isLoading, sharing.errorMessage == nil {
            switch notice {
            case .retry:
                // The retry belongs to the exact card and original answer.
                EmptyView()
            case .accepted(let target):
                feedback {
                    Label("Invitation accepted", systemImage: "checkmark.circle.fill")
                    Button {
                        sharing.viewAccepted(target)
                    } label: {
                        Text(sharing.isVisible(target.ownerID) ? "View event" : "Show calendar and view event")
                            .frame(minHeight: 44)
                    }
                    .accessibilityIdentifier("calendar.viewAccepted")
                }
            case .declined:
                feedback { Label("Invitation declined", systemImage: "checkmark.circle") }
            case .unavailable:
                feedback { Label("This invitation is no longer available.", systemImage: "info.circle") }
            }
        }
    }

    private func feedback<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) { content() }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            Button { sharing.dismissNotice() } label: {
                Image(systemName: "xmark").frame(width: 44, height: 44)
            }
            .accessibilityLabel("Close")
        }
        .font(.community(.subheadline, weight: .semibold))
        .tint(RepbaseTactileDesign.accentText)
        .padding(.leading, 12).padding(.vertical, 4)
        .background(CalendarAgendaStyle.soft, in: RoundedRectangle(cornerRadius: 16))
    }
}
