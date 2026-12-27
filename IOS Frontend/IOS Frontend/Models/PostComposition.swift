import Foundation

/// One row in the composer's picker.
///
/// The three sources are flattened to a title, a subtitle and an id so they can
/// share one list: what differs between a workout, a meal and a calendar entry
/// is where the row came from, not how it is drawn.
nonisolated struct PostCandidate: Identifiable, Hashable, Sendable {
    let kind: PostKind
    /// The backend id of the thing being posted, which is all the create
    /// request carries besides the caption.
    let sourceID: Int
    let title: String
    let subtitle: String
    /// The day it happened, so the composer can offer one day at a time
    /// instead of a list of everything ever recorded.
    let day: Date?

    init(
        kind: PostKind,
        sourceID: Int,
        title: String,
        subtitle: String,
        day: Date? = nil
    ) {
        self.kind = kind
        self.sourceID = sourceID
        self.title = title
        self.subtitle = subtitle
        self.day = day
    }

    /// Unique across sources: two different kinds can hold the same id, since
    /// each is numbered by its own table.
    var id: String { "\(kind.apiValue)-\(sourceID)" }
}

/// The log is optional. Merely browsing it must never change a post's kind
/// or make a record public. Only a confirmed selection carries a source ID.
nonisolated struct PostComposition {
    private(set) var attachment: PostCandidate?
    var caption = ""
    var visibility: PostVisibility = .publicToAll
    var showsWeights = true
    var cookingInstructions = ""

    init(attachment: PostCandidate? = nil) {
        self.attachment = attachment
    }

    mutating func attach(_ item: PostCandidate?) {
        guard item?.id != attachment?.id else { return }
        attachment = item
        cookingInstructions = ""
        // Keep a user's decision to hide their weights if they change sessions.
    }

    struct Submission {
        let kind: PostKind
        let sourceID: Int?
        let caption: String
        let visibility: PostVisibility
        let showsWeights: Bool
        let cookingInstructions: String
    }

    func submission(hasPhoto: Bool, hasVideo: Bool, isTake: Bool) -> Submission? {
        guard attachment != nil || hasPhoto || hasVideo else { return nil }
        let kind = attachment?.kind ?? .media
        guard !isTake || kind != .planner else { return nil }
        return Submission(
            kind: kind,
            sourceID: attachment?.sourceID,
            caption: caption.trimmingCharacters(in: .whitespacesAndNewlines),
            visibility: visibility,
            showsWeights: kind == .workout && showsWeights,
            cookingInstructions: kind == .meal
                ? cookingInstructions.trimmingCharacters(in: .whitespacesAndNewlines)
                : ""
        )
    }
}
