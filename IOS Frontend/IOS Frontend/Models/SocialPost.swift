//
//  SocialPost.swift
//  IOS Frontend
//
//  App-facing shapes for the feed. A post carries a copy of what was posted,
//  taken when it was posted, so a card still draws after the workout or meal
//  behind it has been deleted.
//

import Foundation

/// What a post is of.
///
/// An unrecognised kind is kept rather than rejected. The server may learn to
/// post something this build has never heard of, and the right answer then is
/// one card this app cannot draw, not a feed that fails to load.
nonisolated enum PostKind: Equatable, Hashable, Sendable {
    case workout
    case meal
    case cookbook
    case planner
    /// Someone else's post, passed on. Carries no snapshot of its own: what
    /// it shows is the post it points at.
    case repost
    /// A photo or a video and a caption, made from nothing recorded. No
    /// snapshot either: the picture is the post.
    case media
    case unknown(String)

    init(_ raw: String) {
        switch raw {
        case "workout": self = .workout
        case "meal": self = .meal
        case "cookbook": self = .cookbook
        case "planner": self = .planner
        case "repost": self = .repost
        case "media": self = .media
        default: self = .unknown(raw)
        }
    }

    var apiValue: String {
        switch self {
        case .workout: "workout"
        case .meal: "meal"
        case .cookbook: "cookbook"
        case .planner: "planner"
        case .repost: "repost"
        case .media: "media"
        case .unknown(let raw): raw
        }
    }
}

nonisolated enum PostVisibility: String, CaseIterable, Identifiable, Sendable {
    case publicToAll = "public"
    case followers
    case privateToMe = "private"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .publicToAll: String(localized: "Everyone", bundle: .app, locale: .app)
        case .followers: String(localized: "Followers", bundle: .app, locale: .app)
        case .privateToMe: String(localized: "Only me", bundle: .app, locale: .app)
        }
    }

    var symbol: String {
        switch self {
        case .publicToAll: "globe"
        case .followers: "person.2.fill"
        case .privateToMe: "lock.fill"
        }
    }

    var explanation: String {
        switch self {
        case .publicToAll: String(localized: "Anyone on Rytivo can see this.", bundle: .app, locale: .app)
        case .followers: String(localized: "Only people who follow you.", bundle: .app, locale: .app)
        case .privateToMe: String(localized: "Kept on your profile, shown to nobody else.", bundle: .app, locale: .app)
        }
    }
}

nonisolated struct PostAuthor: Equatable, Hashable, Sendable {
    let id: Int
    var username: String
    var firstName: String
    var lastName: String
    var photoURL: String?

    var displayName: String {
        let full = "\(firstName) \(lastName)".trimmingCharacters(in: .whitespaces)
        return full.isEmpty ? username : full
    }

    var initials: String {
        let parts = [firstName, lastName].filter { !$0.isEmpty }
        guard !parts.isEmpty else { return String(username.prefix(1)).uppercased() }
        return parts.compactMap(\.first).map(String.init).joined().uppercased()
    }
}

nonisolated struct PostExerciseLine: Identifiable, Equatable, Hashable, Sendable {
    let id: Int
    var name: String
    var setCount: Int
    var topSetWeightKg: Decimal?
    var topSetReps: Int?
}

nonisolated struct PostWorkoutSnapshot: Equatable, Hashable, Sendable {
    var title: String
    var workoutType: String?
    var performedAt: Date
    var durationSeconds: Int?
    var activity: String? = nil
    var exerciseCount: Int
    var totalSetCount: Int
    var totalVolumeKg: Decimal?
    var routeDistanceKm: Decimal?
    var exercises: [PostExerciseLine]
    /// False when this came from a page asked for in summary: the figures
    /// above are right, and `exercises` is empty because it was not sent,
    /// not because there are none. The post's own read has them.
    var detailsIncluded: Bool = true

    var plannedActivity: WorkoutActivity? {
        if let activity, let known = WorkoutActivity(rawValue: activity) { return known }
        guard let workoutType, let family = WorkoutType(rawValue: workoutType) else { return nil }
        return .legacyDefault(for: family)
    }

    var canSavePlan: Bool {
        exerciseCount > 0 || plannedActivity?.usesSets == false
    }
}

nonisolated struct PostFoodLine: Identifiable, Equatable, Hashable, Sendable {
    let id: Int
    var name: String
    var servings: Decimal
    var totalCalories: Decimal
}

nonisolated struct PostMealSnapshot: Equatable, Hashable, Sendable {
    var name: String
    var date: String
    var totalCalories: Decimal
    var totalProteinGrams: Decimal
    var totalCarbohydrateGrams: Decimal
    var totalFatGrams: Decimal
    var entries: [PostFoodLine]
    /// How the meal was made, if its author wrote it down.
    ///
    /// Empty for most posts. A meal is a list of foods; this is what somebody
    /// did with them, and only the ones actually cooked have anything to say.
    var cookingInstructions: String = ""
    /// How many foods are in it, from the server. Nil from one that does not
    /// say, where the rows themselves are the count.
    var entryCount: Int? = nil
    /// False when this came from a page asked for in summary; see
    /// `PostWorkoutSnapshot.detailsIncluded`.
    var detailsIncluded: Bool = true

    var foodCount: Int { entryCount ?? entries.count }
}

/// The sound a clip is set to, as its credit line.
nonisolated struct PostSoundCredit: Equatable, Hashable, Sendable {
    let id: Int
    var title: String
    var ownerName: String
}

/// The post a take answers, as its credit line. `author` is nil when the
/// reader may not see the source -- deleted, taken down, made private -- and
/// the card then says only that the original is unavailable.
nonisolated struct PostSourceCredit: Equatable, Hashable, Sendable {
    var postID: Int?
    var authorName: String?
    var title: String?

    var isAvailable: Bool { postID != nil }
}

nonisolated struct PostPlannerSnapshot: Equatable, Hashable, Sendable {
    var kind: String
    var title: String
    var category: String
    var scheduledDate: String
    var scheduledTime: String?
    var isComplete: Bool
}

/// One post as the feed reads it.
///
/// The three snapshots sit side by side with exactly one filled in, matching
/// the contract. A build that meets a fourth kind draws nothing for that post
/// and everything for the rest of the page.
/// A picture chosen for a post, ready to send.
///
/// Base64 in JSON rather than multipart, matching the profile photo and the
/// contract: the generated client needs no separate upload path, and the photo
/// travels with the create so a post is never published without it.
nonisolated struct PostPhoto: Equatable, Hashable, Sendable {
    /// One of the types the contract accepts, e.g. "image/jpeg".
    let contentType: String
    /// The image bytes, base64 encoded, with no `data:` prefix.
    let base64: String
}

/// The post inside a repost.
///
/// A shape of its own rather than a `FeedPost` holding a `FeedPost`, which a
/// struct cannot do. It carries no engagement figures because none are its
/// own: liking a repost likes the repost, and the counts shown belong to
/// whichever card is on screen.
nonisolated struct PostVideoMedia: Equatable, Hashable, Sendable {
    var url: URL?
    var thumbnailURL: URL?
    var status: String
    var processingState: String
    var width: Int
    var height: Int
    var durationMilliseconds: Int
    var canPlay: Bool { status == "approved" && processingState == "ready" && url != nil }
    var failed: Bool { processingState == "failed" }
}

extension FeedPost {
    /// The length of this post's clip, when it has one a reader can play.
    /// Nil is what makes a photo report no playback at all rather than none
    /// watched.
    var playableClipMilliseconds: Int? {
        guard let video, video.canPlay, video.durationMilliseconds > 0 else { return nil }
        return video.durationMilliseconds
    }

    /// The id the feed's player knows this post's clip by: the post that
    /// owns the clip, which for a repost is the one it passes on.
    var playableClipID: Int? {
        guard isPublished, displayed.video?.canPlay == true else { return nil }
        return displayed.id
    }
}

nonisolated struct RepostedPost: Equatable, Hashable, Sendable {
    let id: Int
    var author: PostAuthor
    var kind: PostKind
    var caption: String
    var imageURL: URL?
    /// The same photo at card size. Never nil while `imageURL` is set — the
    /// server falls back to the original rather than answering null.
    var feedImageURL: URL?
    var createdAt: Date
    var workout: PostWorkoutSnapshot?
    var meal: PostMealSnapshot?
    var planner: PostPlannerSnapshot?
    var cookbook: CookbookPostSummary? = nil
    var video: PostVideoMedia? = nil
    var publishedAt: Date? = nil
    var displayDate: Date { publishedAt ?? createdAt }
}

/// Why the For You page put a post in front of somebody.
///
/// Plain strings, as the server sends them: a reason added after this build
/// shipped is one it does not recognise, and its label still reads.
nonisolated struct PostRecommendation: Equatable, Hashable, Sendable {
    /// following, interest, similar, discovery, new_creator, popular or fresh.
    var reason: String
    /// The sentence to show on the card, as written by the server.
    var label: String
}

nonisolated struct FeedPost: Identifiable, Equatable, Hashable, Sendable {
    let id: Int
    var author: PostAuthor
    var kind: PostKind
    var caption: String
    /// The attached photo, if the author chose one. Full size, as posted.
    var imageURL: URL?
    /// The same photo, shrunk to card size on the server.
    ///
    /// A feed draws dozens of these, and the originals are two to four
    /// megabytes each — enough that a scroll on cellular felt like the app
    /// being slow rather than the pictures being big. Never nil while
    /// `imageURL` is set: the server answers with the original when no
    /// smaller copy was worth making.
    var feedImageURL: URL?
    var visibility: PostVisibility
    var createdAt: Date
    var viewerFollowsAuthor: Bool
    /// Set only on your own posts: what this was made from.
    var sourceID: Int?
    var workout: PostWorkoutSnapshot?
    var meal: PostMealSnapshot?
    var planner: PostPlannerSnapshot?
    var cookbook: CookbookPostSummary? = nil

    // What other people have done with it. Counted by the server, because a
    // client only ever sees the page in front of it.
    var likeCount: Int = 0
    var commentCount: Int = 0
    var repostCount: Int = 0
    /// Whether the person reading has already done it, so the buttons can be
    /// drawn in the right state on first paint.
    var viewerHasLiked: Bool = false
    var viewerHasReposted: Bool = false
    /// Whether the reader already took a copy of this post.
    ///
    /// From the server, not from what this run remembers: something saved
    /// last week has to still read as saved on the next launch, or the
    /// button invites a tap that can only answer "already saved".
    var viewerHasSaved: Bool = false
    var viewerBookmarked: Bool = false
    /// Whether the author showed what they lifted. False means the numbers
    /// were held back — which is a different thing from a bodyweight session,
    /// where there were none to show.
    var showsWeights: Bool = true
    /// Whether the reader wrote it. Offering to save your own workout back
    /// into your own workouts is not an offer worth making.
    var viewerIsAuthor: Bool = false
    /// The original, when this is a repost.
    var repostOf: RepostedPost?
    var video: PostVideoMedia? = nil
    /// Why For You showed it. Nil everywhere else -- the following feed,
    /// Discover, a profile -- where a post is there because of who wrote it
    /// or when, and needs no explaining.
    var recommendation: PostRecommendation? = nil
    var publishedAt: Date? = nil
    var moderationStatus: String = "approved"
    /// Set on a take: what it answers. Nil on everything else, and on any
    /// post from a server that does not know about takes.
    var source: PostSourceCredit? = nil
    var isTake: Bool { source != nil }
    /// How many takes of this anybody could see. The same for every reader.
    var takeCount: Int = 0
    /// Whether the reader could post a take of this now.
    var viewerCanTake: Bool = false
    /// How many people have said "I tried this", and whether the reader has.
    /// Only ever their own statement: nothing tracked sets it.
    var triedCount: Int = 0
    var viewerHasTried: Bool = false
    /// The sound its clip is set to, when it has one the reader may hear of.
    var sound: PostSoundCredit? = nil

    var isPublished: Bool { moderationStatus == "approved" }
    var publicationMessage: String? {
        switch moderationStatus {
        case "approved": nil
        case "rejected": String(localized: "Not published after review. Contact support if you think this was a mistake.", bundle: .app, locale: .app)
        case "flagged": String(localized: "Awaiting moderator review. Only you can see this submission.", bundle: .app, locale: .app)
        default: String(localized: "Checking your post. It is not public yet. You can check its status on your profile.", bundle: .app, locale: .app)
        }
    }

    /// A repost has a separate author and engagement, but the same library copy.
    var attachmentID: Int { repostOf?.id ?? id }

    func canKeepAttachment(viewerID: Int?) -> Bool {
        guard isPublished else { return false }
        if let repostOf {
            guard let viewerID else { return false }
            return repostOf.author.id != viewerID
        }
        return !viewerIsAuthor
    }

    func offersWorkoutToSave(viewerID: Int?) -> Bool {
        canKeepAttachment(viewerID: viewerID) && displayed.workout?.canSavePlan == true
    }

    func offersMealToSave(viewerID: Int?) -> Bool {
        canKeepAttachment(viewerID: viewerID) && (displayed.meal?.foodCount ?? 0) > 0
    }

    /// Whether this post can be reported or its author blocked. Neither is
    /// something to offer about yourself.
    var offersModeration: Bool { !viewerIsAuthor }

    /// Whether this build knows how to draw the post at all.
    ///
    /// A repost is drawable when the post underneath it is: it has no snapshot
    /// of its own and never will.
    var isRenderable: Bool {
        if let repostOf {
            return repostOf.workout != nil
                || repostOf.meal != nil
                || repostOf.planner != nil
                || repostOf.cookbook != nil
        }
        return workout != nil || meal != nil || planner != nil || cookbook != nil
    }

    /// What the card actually draws — the original for a repost, itself
    /// otherwise. The engagement figures stay with `self` either way.
    var displayed: RepostedPost {
        repostOf ?? RepostedPost(
            id: id,
            author: author,
            kind: kind,
            caption: caption,
            imageURL: imageURL,
            feedImageURL: feedImageURL,
            createdAt: createdAt,
            workout: workout,
            meal: meal,
            planner: planner,
            cookbook: cookbook,
            video: video,
            publishedAt: publishedAt
        )
    }
}

/// What saving somebody's posted meal produced.
///
/// Carries the name for the same reason the workout one does: saved meal
/// names are unique per person, and everyone has a "Meal 1", so a copy very
/// often lands under a different name and the app has to say which.
nonisolated struct SavedMealOutcome: Equatable, Hashable, Sendable {
    let mealID: Int
    let name: String
    let itemCount: Int
    let wasRenamed: Bool
    /// True when this was already saved and the server made nothing new.
    var wasAlreadySaved = false

    var message: String {
        let items = itemCount == 1
            ? String(localized: "1 item", bundle: .app, locale: .app)
            : String(localized: "\(itemCount) items", bundle: .app, locale: .app)
        // See SavedWorkoutOutcome: saying "Saved!" again for a tap that
        // saved nothing is what got somebody to tap a third time.
        if wasAlreadySaved {
            return String(localized: "\"\(name)\" is already in your saved meals.", bundle: .app, locale: .app)
        }
        if wasRenamed {
            return String(
                localized: "Saved as \"\(name)\" — \(items). You already had one by its own name.",
                bundle: .app,
                locale: .app,
                comment: "The second placeholder is a count, e.g. 3 items or 4 exercises"
            )
        }
        return String(
            localized: "Saved \"\(name)\" to your meals — \(items).",
            bundle: .app,
            locale: .app,
            comment: "The second placeholder is a count, e.g. 3 items or 4 exercises"
        )
    }
}

/// Somebody this reader has blocked.
///
/// `id` is the block's own id, not the person's: lifting a block is a delete
/// of this row, and the person is carried alongside so a list of them is not
/// a profile fetch each.
nonisolated struct BlockedPerson: Identifiable, Equatable, Hashable, Sendable {
    let id: Int
    let person: PostAuthor
}

/// Somebody waiting to be let in to a closed profile.
///
/// `id` is the request rather than the person: approving and declining act on
/// the request, and the same person could ask again after being refused.
nonisolated struct FollowRequestSummary: Identifiable, Equatable, Hashable, Sendable {
    let id: Int
    let requesterID: Int
    let username: String
    let firstName: String
    let lastName: String
    let photoURL: String?

    var displayName: String {
        let full = "\(firstName) \(lastName)".trimmingCharacters(in: .whitespaces)
        return full.isEmpty ? username : full
    }
}

/// Why somebody is reporting a post.
///
/// A fixed list, matching the server's: reports exist to be triaged and
/// counted, which free text does not allow. `detail` on the request is where
/// anything this list does not cover goes.
nonisolated enum PostReportReason: String, CaseIterable, Identifiable, Sendable {
    case spam
    case harassment
    case hate
    case violence
    case nudity
    case harm
    case advice
    case other

    var id: String { rawValue }

    var title: String {
        switch self {
        case .spam: return String(localized: "Spam or misleading", bundle: .app, locale: .app)
        case .harassment: return String(localized: "Harassment or bullying", bundle: .app, locale: .app)
        case .hate: return String(localized: "Hate speech", bundle: .app, locale: .app)
        case .violence: return String(localized: "Violence or threats", bundle: .app, locale: .app)
        case .nudity: return String(localized: "Nudity or sexual content", bundle: .app, locale: .app)
        case .harm: return String(localized: "Promotes self-harm or disordered eating", bundle: .app, locale: .app)
        case .advice: return String(localized: "Dangerous or false advice", bundle: .app, locale: .app)
        case .other: return String(localized: "Something else", bundle: .app, locale: .app)
        }
    }
}

/// What saving somebody's posted workout produced.
///
/// The name is carried because it is not always the one on the post: workout
/// names are unique per person, so a copy of a "Push Day" you already have
/// arrives under a name saying where it came from, and the app has to be able
/// to tell you which one you got.
nonisolated struct SavedWorkoutOutcome: Equatable, Hashable, Sendable {
    let workoutID: Int
    let name: String
    let exerciseCount: Int
    let wasRenamed: Bool
    /// True when this was already saved and the server made nothing new.
    var wasAlreadySaved = false

    var message: String {
        let exercises = exerciseCount == 1
            ? String(localized: "1 exercise", bundle: .app, locale: .app)
            : String(localized: "\(exerciseCount) exercises", bundle: .app, locale: .app)
        // Said plainly rather than as another "Saved!". Repeating the
        // success of the first tap is how somebody ends up tapping a third
        // time looking for the copy they think did not arrive.
        if wasAlreadySaved {
            return String(localized: "\"\(name)\" is already in your workouts.", bundle: .app, locale: .app)
        }
        if wasRenamed {
            return String(
                localized: "Saved as \"\(name)\" — \(exercises). You already had one by its own name.",
                bundle: .app,
                locale: .app,
                comment: "The second placeholder is a count, e.g. 3 items or 4 exercises"
            )
        }
        return String(
            localized: "Saved \"\(name)\" to your workouts — \(exercises).",
            bundle: .app,
            locale: .app,
            comment: "The second placeholder is a count, e.g. 3 items or 4 exercises"
        )
    }
}

extension PostExerciseLine {
    /// The name in the reader's language when it is a library exercise; a
    /// name somebody typed stays as they wrote it.
    var displayName: String { ExerciseLibrary.displayName(name) }
}
