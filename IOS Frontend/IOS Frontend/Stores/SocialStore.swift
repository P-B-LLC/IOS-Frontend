//
//  SocialStore.swift
//  IOS Frontend
//
//  The feed, and posting to it. Holds what the server last said and nothing
//  else.
//

import Foundation
import Observation

/// The two waits in sending a post with a clip: making the post, then
/// putting the clip on it. And the one in giving up on a post whose clip
/// never arrived, which the sheet waits on just the same.
nonisolated enum PostingStep: Equatable, Sendable {
    case publishing
    case uploadingVideo
    case discarding
}

@MainActor
@Observable
final class SocialStore {
    private var repository: SocialAPIRepository?
    var chatRepository: SocialAPIRepository? { repository }
    var chatSession: UUID { connectionGeneration }
    func isBlockedForChat(_ id: Int) -> Bool { locallyBlockedAuthorIDs.contains(id) }
    private var connectionGeneration = UUID()
    private let likes = SocialLikeCoordinator()
    private var publications = SocialPublicationCoordinator<FeedPost>()
    private var followingReadID = UUID()
    private var forYouReadID = UUID()
    private(set) var publicationReceipt: SocialPublicationReceipt?
    private var isRefreshingPublicationStatuses = false
    /// Where the next page starts. Nil once the feed has been read to the end.
    private var nextCursor: String?
    /// Whether the following feed has no more pages, so the Following tab can
    /// say the reader is caught up.
    private(set) var hasReachedEnd = false

    private(set) var feed: [FeedPost] = []
    private(set) var isLoading = false
    private(set) var isLoadingMore = false
    private(set) var isPosting = false
    /// What a post on its way out is doing, so the sheet can say which wait
    /// this is. A clip is the long one, and "Posting…" over a minute of it
    /// reads as stuck.
    private(set) var postingStep: PostingStep?
    private(set) var errorMessage: String?
    /// Whether the failure behind `errorMessage` is worth offering a retry
    /// for. An outage is; a refusal under community standards is not, and a
    /// retry button in front of one invites pressing it until it works.
    private(set) var errorIsRetryable = false
    /// Set when a post goes out, so a screen can say so and move on.
    private(set) var lastPosted: FeedPost?
    private(set) var followersByUser: [Int: [PostAuthor]] = [:]
    private(set) var followingByUser: [Int: [PostAuthor]] = [:]
    private(set) var changingFollowFor: Set<Int> = []
    /// What has happened to the signed-in user, newest first.
    private(set) var notifications: [SocialNotification] = []
    private(set) var isLoadingNotifications = false
    private(set) var hasLoadedNotifications = false
    private(set) var notificationsError: String?
    private(set) var notificationReadError: String?
    private var notificationLoadID = UUID()
    private var notificationEpoch = UUID()
    private var notificationCountID = UUID()
    private var notificationReads = SocialNotificationReadState()
    private var isMarkingNotificationsRead = false

    var notificationGroups: [SocialNotificationGroup] {
        SocialNotificationGrouping.groups(from: notifications)
    }
    /// How many of those have not been seen. Kept apart from the list because
    /// the badge is wanted in places that have no reason to load the page.
    private(set) var unreadNotifications = 0
    /// People asking to follow the signed-in user, newest first.
    private(set) var followRequests: [FollowRequestSummary] = []
    /// Requests being answered, so a row cannot be approved twice while the
    /// first answer is still in the air.
    private(set) var answeringRequests: Set<Int> = []
    /// People this viewer has asked to follow and not been answered by.
    ///
    /// Held here as well as on the profile payload because the payload is a
    /// snapshot: after the tap that made the request, the button has to change
    /// without the profile being fetched again.
    private(set) var requestedUserIDs: Set<Int> = []
    /// What a follow tap still in flight is expected to make of the
    /// relationship, shown at once so the button answers the tap. Removed
    /// when the server answers: kept on success, put back on failure.
    private(set) var pendingFollow: [Int: FollowRelationship.Outgoing] = [:]

    /// Where the viewer stands with this person, both ways round, for any
    /// button that follows or unfollows.
    ///
    /// Read from the lists the store keeps rather than from a profile payload,
    /// so every screen showing this person agrees, and agrees again the moment
    /// a tap anywhere changes it. The payload's own answers are only used
    /// until the viewer's lists have been read.
    func relationship(
        with personID: Int,
        viewerID: Int?,
        isPrivate: Bool = false,
        viewerFollowsHint: Bool = false,
        requestedHint: Bool = false,
        followsViewerHint: Bool? = nil
    ) -> FollowRelationship {
        let outgoing: FollowRelationship.Outgoing
        if let pending = pendingFollow[personID] {
            outgoing = pending
        } else if let viewerID, let following = followingByUser[viewerID] {
            outgoing = following.contains { $0.id == personID }
                ? .following
                : (requestedUserIDs.contains(personID) ? .requested : .none)
        } else {
            outgoing = viewerFollowsHint ? .following
                : (requestedHint || requestedUserIDs.contains(personID) ? .requested : .none)
        }
        let followsViewer = viewerID
            .flatMap { followersByUser[$0] }
            .map { followers in followers.contains { $0.id == personID } }
            ?? followsViewerHint
        return FollowRelationship(outgoing: outgoing, followsViewer: followsViewer, isPrivate: isPrivate)
    }

    var isConnected: Bool { repository != nil }

    init() {}

    // MARK: - Failures

    /// The one place a failure becomes something a screen can show.
    ///
    /// Two things travel together: what to say, and whether offering a retry
    /// would be honest. Set apart, `errorIsRetryable` ends up describing the
    /// failure before last — which is how a refusal acquires a retry button.
    private func showFailure(_ error: Error) {
        errorMessage = error.userFacingMessage
        errorIsRetryable = error.isRetryableFailure
    }

    /// For the few failures the store states itself rather than catching.
    /// None of them are worth retrying by the same route.
    private func showFailure(message: String) {
        errorMessage = message
        errorIsRetryable = false
    }

    // MARK: - The server

    func connect(configuration: APIConfiguration, token: String) async {
        // A reconnect is also an account boundary; never retain another
        // account's pending submissions, receipt, or in-flight read state.
        disconnect()
        let generation = UUID()
        connectionGeneration = generation
        isLoading = true
        clearError()
        defer { if connectionGeneration == generation { isLoading = false } }

        do {
            let repository = try SocialAPIRepository(
                configuration: configuration,
                token: token
            )
            self.repository = repository
            // Before the first feed is asked for, so it is asked for in the
            // shape this account has been given. A failure leaves the last
            // answer standing, for at most a day.
            await refreshFeatures()

            let readRevision = publications.revision
            let page = try await repository.feed(summaries: SocialFeedExperience.isEnabled)
            guard connectionGeneration == generation else { return }
            feed = reconcilePublicPage(page.posts, readRevision: readRevision, prependOwn: true)
            nextCursor = page.nextCursor
            hasReachedEnd = page.nextCursor == nil
        } catch {
            guard connectionGeneration == generation else { return }
            repository = nil
            showFailure(error)
        }
    }

    /// Bumped when the server's answer changes, so a view can follow it.
    private(set) var featuresRevision = 0

    /// Asks the server which parts of the new Social this account has.
    func refreshFeatures() async {
        guard let repository else { return }
        let generation = connectionGeneration
        guard let features = try? await repository.features(),
              connectionGeneration == generation else { return }
        if features != SocialFeedExperience.server() { featuresRevision += 1 }
        if features.discoveryV2 != SocialFeedExperience.server().discoveryV2 {
            discoverReadID = UUID()
            hasLoadedDiscover = false
            discoverNextCursor = nil
            isLoadingDiscover = false
            isLoadingMoreDiscover = false
        }
        bookmarksEnabled = features.privateBookmarks == true
        if !bookmarksEnabled {
            savedMediaReadID = UUID()
            savedMedia = []
            savedMediaCursor = nil
            loadingSavedMedia = false
        }
        SocialFeedExperience.remember(features)
    }

    func disconnect() {
        SocialFeedExperience.forget()
        likes.reset()
        publications.reset()
        publicationReceipt = nil
        isRefreshingPublicationStatuses = false
        followingReadID = UUID()
        forYouReadID = UUID()
        connectionGeneration = UUID()
        repository = nil
        feed = []
        nextCursor = nil
        hasReachedEnd = false
        isLoading = false
        isLoadingMore = false
        isPosting = false
        postingStep = nil
        clearError()
        lastPosted = nil
        // Results name real people and are answered per reader — a block is
        // applied against whoever asked — so they belong to the account that
        // searched and must not outlive it.
        clearSearch()
        followersByUser = [:]
        followingByUser = [:]
        changingFollowFor = []
        pendingFollow = [:]
        // Who is waiting on this account, and who this account is waiting on.
        // Both belong to whoever was signed in, and neither may outlive them.
        followRequests = []
        answeringRequests = []
        requestedUserIDs = []
        clearNotificationState()
        // One account's count must never sit on the icon for the next. Signing
        // out is not reading them, so this clears the number without touching
        // what the server still holds as unread.
        Task { await NotificationScheduler.shared.setBadge(0) }
        // One account's threads must never be shown to the next.
        comments = [:]
        locallyBlockedAuthorIDs = []
        openedPosts = [:]
        takesByPost = [:]
        takeCursors = [:]
        loadingTakesFor = []
        failedTakesFor = []
        detailedPosts = [:]
        loadingDetailsFor = []
        failedDetailsFor = []
        authorPosts = [:]
        loadingCommentsFor = []
        loadingPostsFor = []
        isSendingComment = false
        lastSavedWorkout = nil
        lastSavedMeal = nil
        lastModerationMessage = nil
        blockedPeople = []
        // A load still in flight for the last account finishes into a stale
        // generation and leaves its flag alone, so clear it here or the next
        // account's Discover never loads.
        isLoadingBlocks = false
        discoverPosts = []
        isLoadingDiscover = false
        hasLoadedDiscover = false
        isLoadingMoreDiscover = false
        discoverNextCursor = nil
        discoverReadID = UUID()
        savedMedia = []
        savedMediaCursor = nil
        savedMediaReadID = UUID()
        loadingSavedMedia = false
        pendingBookmarks = []
        bookmarksEnabled = false
        savingMealFor = []
        savingWorkoutFor = []
        savedWorkoutIDs = [:]
        saveErrors = [:]
        commentErrors = [:]
        commentReads = [:]
        // What For You knows is about whoever was signed in: their page,
        // what they dismissed, what they have looked at, who is suggested to
        // them. None of it may reach the next account, the unsent viewings
        // least of all.
        forYou = []
        forYouCursor = nil
        hasReachedEndOfForYou = false
        hasLoadedForYou = false
        isLoadingForYou = false
        isLoadingMoreForYou = false
        dismissals = [:]
        wantedPostIDs = []
        impressionFlush?.cancel()
        impressionFlush = nil
        attention.reset()
        attentionQueue.reset()
        forYouPreferences = nil
        forYouPreferencesError = nil
        isSavingForYouPreferences = false
        forYouNeedsReranking = false
        suggestedPeople = []
        dismissedSuggestionIDs = []
        hasLoadedSuggestions = false
    }

    // MARK: - Reading

    func refresh() async {
        guard let repository else { return }
        let generation = connectionGeneration
        let readID = UUID()
        followingReadID = readID
        clearError()
        let readRevision = publications.revision
        do {
            let page = try await repository.feed(summaries: SocialFeedExperience.isEnabled)
            guard connectionGeneration == generation, followingReadID == readID else { return }
            feed = reconcilePublicPage(page.posts, readRevision: readRevision, prependOwn: true)
            nextCursor = page.nextCursor
            hasReachedEnd = page.nextCursor == nil
            await refreshPendingPublications(using: repository, generation: generation)
        } catch {
            guard connectionGeneration == generation, followingReadID == readID else { return }
            showFailure(error)
        }
    }

    /// Reads the next page when the last card comes into view.
    ///
    /// Guarded against being asked twice at once: scrolling fires this on
    /// several rows in quick succession, and two pages read from the same
    /// cursor would put the same posts in the list twice.
    func loadMore() async {
        guard let repository,
              let cursor = nextCursor,
              !hasReachedEnd,
              !isLoadingMore
        else { return }

        let generation = connectionGeneration
        let readID = followingReadID
        let readRevision = publications.revision
        isLoadingMore = true
        defer { if connectionGeneration == generation { isLoadingMore = false } }

        do {
            let page = try await repository.feed(after: cursor, summaries: SocialFeedExperience.isEnabled)
            guard connectionGeneration == generation, followingReadID == readID, nextCursor == cursor else { return }
            // Filtered against what is already held rather than appended
            // blindly: a post written between two page reads shifts the
            // boundary, and the cursor is a position, not a promise.
            let next = reconcilePublicPage(page.posts, readRevision: readRevision, prependOwn: false)
            feed = publications.publicPage(feed + next, prependOwn: true)
            nextCursor = page.nextCursor
            hasReachedEnd = page.nextCursor == nil
        } catch {
            guard connectionGeneration == generation else { return }
            showFailure(error)
        }
    }

    func loadRelationships(for userID: Int) async {
        guard let repository else { return }
        let generation = connectionGeneration
        do {
            async let followers = repository.followers(of: userID)
            async let following = repository.following(of: userID)
            let values = try await (followers, following)
            guard connectionGeneration == generation else { return }
            followersByUser[userID] = values.0
            followingByUser[userID] = values.1
        } catch {
            guard connectionGeneration == generation else { return }
            showFailure(error)
        }
    }

    /// Follows, unfollows, requests or withdraws a request.
    ///
    /// The button changes at once -- `pendingFollow` holds what the tap is
    /// expected to do -- and the server's answer then settles it: a closed
    /// profile answers a follow with a request, and a failure puts the button
    /// back where it was and says why. A second tap while one is in flight is
    /// ignored, which is what keeps rapid tapping from sending a follow and an
    /// unfollow that could land in either order. The server allows one follow
    /// per pair, so even a repeated request cannot make a duplicate.
    @discardableResult
    func setFollowing(_ follows: Bool, user: PostAuthor, viewerID: Int?, expectsRequest: Bool = false) async -> Bool {
        guard let repository, !changingFollowFor.contains(user.id) else { return false }
        let generation = connectionGeneration
        changingFollowFor.insert(user.id)
        pendingFollow[user.id] = follows ? (expectsRequest ? .requested : .following) : FollowRelationship.Outgoing.none
        defer {
            if connectionGeneration == generation {
                changingFollowFor.remove(user.id)
                pendingFollow.removeValue(forKey: user.id)
            }
        }
        do {
            if follows {
                // A closed profile cannot be followed outright; the same tap
                // leaves a request instead, and the button has to say so
                // rather than claiming a follow that did not happen.
                let outcome = try await repository.follow(user.id)
                guard connectionGeneration == generation else { return false }
                switch outcome {
                case .requested:
                    requestedUserIDs.insert(user.id)
                    return true
                case .following:
                    requestedUserIDs.remove(user.id)
                }
            } else {
                try await repository.unfollow(user.id)
                guard connectionGeneration == generation else { return false }
                // Unfollowing and withdrawing a request are the same call and
                // the same button, so both states clear together.
                requestedUserIDs.remove(user.id)
            }
            applyToAuthor(user.id) { $0.viewerFollowsAuthor = follows }
            hasLoadedDiscover = false
            // Patched in place first, so the button does not flick back to
            // its old state between the answer and the reload behind it.
            if let viewerID {
                if follows {
                    if followingByUser[viewerID]?.contains(where: { $0.id == user.id }) == false {
                        followingByUser[viewerID]?.insert(user, at: 0)
                    }
                } else {
                    followingByUser[viewerID]?.removeAll { $0.id == user.id }
                }
                pendingFollow.removeValue(forKey: user.id)
                await loadRelationships(for: viewerID)
            }
            return true
        } catch {
            guard connectionGeneration == generation else { return false }
            showFailure(error)
            return false
        }
    }

    // MARK: - What has happened to you

    func loadNotifications() async {
        guard let repository else { return }
        let generation = connectionGeneration
        let epoch = notificationEpoch
        let requestID = UUID()
        notificationLoadID = requestID
        isLoadingNotifications = true
        notificationsError = nil
        defer {
            if connectionGeneration == generation, notificationEpoch == epoch,
               notificationLoadID == requestID { isLoadingNotifications = false }
        }
        do {
            let loaded = try await repository.notifications()
            guard connectionGeneration == generation, notificationEpoch == epoch,
                  notificationLoadID == requestID, !Task.isCancelled else { return }
            notificationReads.retain(Set(loaded.map(\.id)))
            notifications = notificationReads.applyingConfirmedReads(to: loaded)
                .filter { !locallyBlockedAuthorIDs.contains($0.actorID) }
            hasLoadedNotifications = true
            // An approval is the answer to a request this device is still
            // drawing as pending. The button reads a profile snapshot that
            // only changes on a refetch, so it went on saying "Requested"
            // after they had been let in.
            //
            // It did tend to right itself, because the way somebody learns
            // they were approved is this page, and the way they act on it is
            // to open the profile — which refetches. That is luck in the
            // shape of a fix, and it fails for anyone who reads the row and
            // goes somewhere else.
            for row in loaded where row.kind == .followApproved {
                requestedUserIDs.remove(row.actorID)
            }
        } catch {
            guard connectionGeneration == generation, notificationEpoch == epoch,
                  notificationLoadID == requestID, !Task.isCancelled else { return }
            notificationsError = error.userFacingMessage
        }
    }

    func refreshUnreadNotificationCount() async {
        guard let repository else { return }
        let generation = connectionGeneration
        let epoch = notificationEpoch
        let requestID = UUID()
        notificationCountID = requestID
        // Quietly: this runs to draw a dot, and a failed count is not worth a
        // message across a page somebody is reading for another reason.
        if let count = try? await repository.unreadNotificationCount(),
           connectionGeneration == generation, notificationEpoch == epoch,
           notificationCountID == requestID {
            unreadNotifications = count
            await NotificationScheduler.shared.setBadge(count)
        }
    }

    /// Called for the event IDs in a visible card. Never marks undisplayed
    /// activity or an arrival newer than the response currently on screen.
    /// Requests coalesce and serialize, so a slower count cannot undo a newer
    /// confirmation. Older servers are read-only here until they advertise
    /// scoped-read support; sending IDs to the legacy endpoint is unsafe.
    func markNotificationsRead(ids: [Int]) async {
        guard let repository else { return }
        notificationReads.enqueue(ids, in: notifications)
        guard !isMarkingNotificationsRead, !notificationReads.pending.isEmpty else { return }
        let generation = connectionGeneration
        let epoch = notificationEpoch
        isMarkingNotificationsRead = true
        notificationReadError = nil
        defer {
            if connectionGeneration == generation, notificationEpoch == epoch {
                isMarkingNotificationsRead = false
            }
        }
        while !notificationReads.pending.isEmpty {
            guard connectionGeneration == generation, notificationEpoch == epoch else { return }
            let batch = notificationReads.takeBatch()
            do {
                let unread = try await repository.markNotificationsRead(ids: batch)
                guard connectionGeneration == generation, notificationEpoch == epoch else { return }
                notificationReads.complete(batch)
                notifications = notificationReads.applyingConfirmedReads(to: notifications)
                // A count request started before this confirmation is stale.
                notificationCountID = UUID()
                unreadNotifications = unread
                await NotificationScheduler.shared.setBadge(unread)
            } catch {
                guard connectionGeneration == generation, notificationEpoch == epoch else { return }
                notificationReads.retry(batch)
                if !Task.isCancelled { notificationReadError = error.userFacingMessage }
                return
            }
        }
    }

    func retryNotificationReads() async {
        await markNotificationsRead(ids: [])
    }

    private func clearNotificationState() {
        notificationEpoch = UUID()
        notificationLoadID = UUID()
        notificationCountID = UUID()
        notificationReads = SocialNotificationReadState()
        isMarkingNotificationsRead = false
        notifications = []
        unreadNotifications = 0
        isLoadingNotifications = false
        hasLoadedNotifications = false
        notificationsError = nil
        notificationReadError = nil
    }

    // MARK: - Requests waiting on you

    func loadFollowRequests() async {
        guard let repository else { return }
        let generation = connectionGeneration
        do {
            let loaded = try await repository.followRequests()
            guard connectionGeneration == generation else { return }
            followRequests = loaded
        } catch {
            guard connectionGeneration == generation else { return }
            showFailure(error)
        }
    }

    /// Lets somebody in, or turns them away.
    ///
    /// The row goes either way, which is what both answers have in common: a
    /// declined request leaves nothing on file, because a record of having
    /// been refused is a note about somebody they cannot see.
    func answerFollowRequest(
        _ request: FollowRequestSummary,
        approve: Bool
    ) async {
        guard let repository, !answeringRequests.contains(request.id) else { return }
        answeringRequests.insert(request.id)
        defer { answeringRequests.remove(request.id) }
        let generation = connectionGeneration
        do {
            if approve {
                try await repository.approveFollowRequest(request.id)
            } else {
                try await repository.declineFollowRequest(request.id)
            }
            guard connectionGeneration == generation else { return }
            followRequests.removeAll { $0.id == request.id }
        } catch {
            guard connectionGeneration == generation else { return }
            showFailure(error)
        }
    }

    // MARK: - Posting

    /// Shares a workout, meal or planner entry the signed-in user owns, or --
    /// as `.media`, with no source -- a photo or a video on its own.
    ///
    /// Returns whether it went out, so the sheet that called it knows whether
    /// to close. The new post is put at the top of the feed rather than the
    /// feed being read again: it is the newest thing there by definition.
    @discardableResult
    func post(
        kind: PostKind,
        sourceID: Int?,
        caption: String,
        visibility: PostVisibility,
        showsWeights: Bool = true,
        photo: PostPhoto? = nil,
        cookingInstructions: String = "",
        video: PostVideoDraft? = nil,
        takeOf: Int? = nil
    ) async -> Bool {
        guard !isPosting else { return false }
        guard let repository else {
            showFailure(message: String(localized: "Connect to Rytivo before posting.", bundle: .app, locale: .app))
            return false
        }

        let generation = connectionGeneration
        isPosting = true
        postingStep = .publishing
        lastPosted = nil
        clearError()
        defer {
            if connectionGeneration == generation {
                isPosting = false
                postingStep = nil
            }
        }

        do {
            if let video { try await video.validate() }
            let posted = try await repository.post(
                kind: kind,
                sourceID: sourceID,
                caption: caption,
                visibility: visibility,
                showsWeights: showsWeights,
                photo: photo,
                cookingInstructions: cookingInstructions,
                expectsVideo: video != nil,
                takeOf: takeOf
            )
            guard connectionGeneration == generation else { return false }
            publications.trackSubmission(id: posted.id, awaitingAttachment: video != nil)
            lastPosted = posted
            openedPosts[posted.id] = posted
            replace(posted)
            if let video {
                postingStep = .uploadingVideo
                let updated = try await repository.uploadVideo(postID: posted.id, draft: video)
                guard connectionGeneration == generation else { return false }
                publications.attachmentFinished(id: posted.id)
                replace(updated)
                lastPosted = updated
            }
            lastModerationMessage = lastPosted?.publicationMessage
            return true
        } catch {
            guard connectionGeneration == generation else { return false }
            showFailure(error)
            return false
        }
    }

    func delete(_ post: FeedPost) {
        guard let repository else { return }
        let generation = connectionGeneration
        Task {
            do {
                try await repository.delete(post.id)
                guard connectionGeneration == generation else { return }
                removePost(id: post.id)
            } catch {
                guard connectionGeneration == generation else { return }
                showFailure(error)
            }
        }
    }

    /// Removes a post the sheet saved and is now giving up on, and says
    /// whether it is gone. Awaited, unlike `delete`, because the sheet closes
    /// on the answer.
    func discard(postID: Int) async -> Bool {
        guard let repository, !isPosting else { return false }
        let generation = connectionGeneration
        isPosting = true
        postingStep = .discarding
        clearError()
        defer {
            if generation == connectionGeneration {
                isPosting = false
                postingStep = nil
            }
        }
        do {
            try await repository.delete(postID)
            guard generation == connectionGeneration else { return false }
            // Everywhere, not just the feed: the publications coordinator
            // still holds it as the author's own submission, and would put it
            // back on their profile at the next page it merges.
            removePost(id: postID)
            return true
        } catch {
            guard generation == connectionGeneration else { return false }
            showFailure(error)
            return false
        }
    }

    func retryVideo(postID: Int, draft: PostVideoDraft) async -> Bool {
        guard let repository, !isPosting else { return false }
        let generation = connectionGeneration
        isPosting = true
        postingStep = .uploadingVideo
        publications.trackSubmission(id: postID, awaitingAttachment: true)
        feed = publications.publicPage(feed, prependOwn: true)
        forYou = ownRecommendation(publications.publicPage(forYou, prependOwn: true))
        clearError()
        defer {
            if generation == connectionGeneration {
                isPosting = false
                postingStep = nil
            }
        }
        do {
            let updated = try await repository.retryVideo(postID: postID, draft: draft)
            guard generation == connectionGeneration else { return false }
            publications.attachmentFinished(id: postID)
            replace(updated)
            lastPosted = updated
            lastModerationMessage = updated.publicationMessage
            return true
        } catch {
            guard generation == connectionGeneration else { return false }
            showFailure(error)
            return false
        }
    }

    func refreshVideo(postID: Int) async throws -> PostVideoMedia? {
        guard let repository else { throw CancellationError() }
        let generation = connectionGeneration
        let readRevision = publications.revision
        let updated = try await repository.post(withID: postID)
        guard generation == connectionGeneration else { throw CancellationError() }
        guard replace(updated, readRevision: readRevision) else { return post(withID: postID)?.video }
        return updated.video
    }

    func recordVideoPlayback(postID: Int, failed: Bool) async {
        guard let repository else { return }
        await repository.recordVideoPlayback(postID: postID, failed: failed)
    }

    // MARK: - Liking and reposting

    /// All copies of an original post share one pending like operation.
    func isLikePending(_ post: FeedPost) -> Bool {
        likes.isPending(post.repostOf?.id ?? post.id)
    }

    func toggleLike(_ post: FeedPost) async {
        guard let repository else { return }
        let generation = connectionGeneration
        let originalID = post.repostOf?.id ?? post.id
        let current = self.post(withID: originalID) ?? self.post(withID: post.id) ?? post
        let wanted = !current.viewerHasLiked
        do {
            guard let saved = try await likes.submit(postID: originalID, operation: {
                let result = try await repository.setLiked(wanted, postID: originalID)
                return .init(liked: result.viewerHasLiked, count: result.likeCount)
            }), connectionGeneration == generation else { return }
            // Patch only like fields: a like response must not overwrite a
            // caption, comment count or repost changed while it was in flight.
            applyLike(saved, originalID: originalID)
        } catch {
            guard connectionGeneration == generation else { return }
            showFailure(error)
        }
    }

    /// Posts whose "I tried this" is on its way, so a second tap waits.
    private(set) var triedPending: Set<Int> = []

    /// Says "I tried this" about a post, or takes it back.
    ///
    /// Only ever from this tap. Nothing the reader tracks -- a workout
    /// finished from a saved copy, a meal logged -- calls this for them.
    func toggleTried(_ post: FeedPost) async {
        guard let repository else { return }
        let generation = connectionGeneration
        let id = post.id
        guard post.repostOf == nil, !triedPending.contains(id) else { return }
        let current = self.post(withID: id) ?? post
        triedPending.insert(id)
        defer { triedPending.remove(id) }
        do {
            let saved = try await repository.setTried(!current.viewerHasTried, postID: id)
            guard connectionGeneration == generation else { return }
            applyTried(tried: saved.viewerHasTried, count: saved.triedCount, originalID: id)
        } catch {
            guard connectionGeneration == generation else { return }
            showFailure(error)
        }
    }

    private func applyTried(tried: Bool, count: Int, originalID: Int) {
        func update(_ post: inout FeedPost) {
            guard post.id == originalID else { return }
            post.viewerHasTried = tried
            post.triedCount = max(0, count)
        }
        for index in feed.indices { update(&feed[index]) }
        for index in forYou.indices { update(&forYou[index]) }
        for index in discoverPosts.indices { update(&discoverPosts[index]) }
        for index in savedMedia.indices { update(&savedMedia[index]) }
        for index in searchedPosts.indices { update(&searchedPosts[index]) }
        for id in Array(openedPosts.keys) {
            if var post = openedPosts[id] { update(&post); openedPosts[id] = post }
        }
        for author in Array(authorPosts.keys) {
            guard var posts = authorPosts[author] else { continue }
            for index in posts.indices { update(&posts[index]) }
            authorPosts[author] = posts
        }
    }

    private func applyLike(_ saved: SocialLikeCoordinator.Confirmation, originalID: Int) {
        updateOriginal(originalID) {
            $0.viewerHasLiked = saved.liked
            $0.likeCount = max(0, saved.count)
        }
    }

    private func updateOriginal(_ originalID: Int, change: (inout FeedPost) -> Void) {
        func update(_ post: inout FeedPost) {
            if post.attachmentID == originalID { change(&post) }
        }
        for index in feed.indices { update(&feed[index]) }
        for index in forYou.indices { update(&forYou[index]) }
        for index in discoverPosts.indices { update(&discoverPosts[index]) }
        for index in savedMedia.indices { update(&savedMedia[index]) }
        for index in searchedPosts.indices { update(&searchedPosts[index]) }
        for id in Array(openedPosts.keys) {
            if var post = openedPosts[id] { update(&post); openedPosts[id] = post }
        }
        for author in Array(authorPosts.keys) {
            guard var posts = authorPosts[author] else { continue }
            for index in posts.indices { update(&posts[index]) }
            authorPosts[author] = posts
        }
        for source in Array(takesByPost.keys) {
            guard var posts = takesByPost[source] else { continue }
            for index in posts.indices { update(&posts[index]) }
            takesByPost[source] = posts
        }
        publications.mutate(where: { $0.attachmentID == originalID }, change)
    }

    /// Passes a post on, or takes it back.
    ///
    /// Not optimistic, unlike a like. A repost puts something on other
    /// people's feeds, and showing it as done before the server agrees is a
    /// claim about what they can see.
    func toggleRepost(_ post: FeedPost) async {
        guard let repository else { return }
        let generation = connectionGeneration
        let wanted = !post.viewerHasReposted

        do {
            let saved = try await repository.setReposted(wanted, postID: post.id)
            guard connectionGeneration == generation else { return }
            updateOriginal(saved.id) {
                $0.viewerHasReposted = saved.viewerHasReposted
                $0.repostCount = saved.repostCount
            }
            if !wanted && post.repostOf != nil && post.viewerIsAuthor { removePost(id: post.id) }
        } catch {
            guard connectionGeneration == generation else { return }
            showFailure(error)
        }
    }

    // MARK: - For You

    /// Posts the server picked for the reader, best first, each carrying why.
    ///
    /// Its own list rather than a view over `feed`: the server ranks it, the
    /// following feed is the people chosen in the order they posted, and the
    /// two answer different questions.
    private(set) var forYou: [FeedPost] = []
    private(set) var isLoadingForYou = false
    private(set) var isLoadingMoreForYou = false
    private(set) var hasReachedEndOfForYou = false
    /// Whether a first page has been asked for on this connection, so opening
    /// the tab ranks once rather than on every appearance.
    private(set) var hasLoadedForYou = false
    private var forYouCursor: String?
    /// Posts the reader said "not interested" or "fewer like this" to here.
    /// Kept in the list and drawn as a line with an undo: a mis-tap should
    /// cost one more tap, not the post.
    private(set) var dismissals: [Int: ForYouDismissal] = [:]
    /// Posts the reader asked for more like here. The card stays; its menu
    /// shows the choice, and is the way to take it back.
    private(set) var wantedPostIDs: Set<Int> = []

    /// Ranks afresh and replaces the page. What is on screen is sent first,
    /// so the ranking about to be made already knows it was seen.
    func loadForYou() async {
        guard let repository, !isLoadingForYou else { return }
        let generation = connectionGeneration
        let readID = UUID()
        forYouReadID = readID
        isLoadingForYou = true
        defer { if connectionGeneration == generation { isLoadingForYou = false } }
        await finishImpressions()
        guard connectionGeneration == generation, forYouReadID == readID else { return }
        let readRevision = publications.revision
        do {
            let page = try await repository.forYou(summaries: SocialFeedExperience.isEnabled)
            guard connectionGeneration == generation, forYouReadID == readID else { return }
            publications.acknowledgeFirstPage(readRevision: readRevision)
            forYou = ownRecommendation(reconcilePublicPage(page.posts, readRevision: readRevision, prependOwn: true))
            if let receipt = publicationReceipt, !forYou.contains(where: { $0.id == receipt.postID }) {
                publicationReceipt = nil
            }
            forYouCursor = page.nextCursor
            hasReachedEndOfForYou = page.nextCursor == nil
            hasLoadedForYou = true
            dismissals = [:]
            wantedPostIDs = []
            forYouNeedsReranking = false
            await refreshPendingPublications(using: repository, generation: generation)
        } catch {
            guard connectionGeneration == generation else { return }
            showFailure(error)
        }
    }

    /// The next stretch, as the last card comes into view. Guarded against
    /// being asked twice at once, like `loadMore`.
    func loadMoreForYou() async {
        guard let repository,
              let cursor = forYouCursor,
              !hasReachedEndOfForYou,
              !isLoadingMoreForYou
        else { return }

        let generation = connectionGeneration
        let readID = forYouReadID
        let readRevision = publications.revision
        isLoadingMoreForYou = true
        defer { if connectionGeneration == generation { isLoadingMoreForYou = false } }

        // Sent first for the same reason as a refresh: the server re-ranks the
        // rest of the session for what the reader has done, and what they
        // scrolled past is part of that.
        await flushImpressions()
        do {
            let page = try await repository.forYou(after: cursor, summaries: SocialFeedExperience.isEnabled)
            guard connectionGeneration == generation, forYouReadID == readID, forYouCursor == cursor else { return }
            // The server never repeats a post within a session; a session that
            // expired starts again from the top, and that can. A duplicate id
            // in a ForEach is a crash, so it is filtered here.
            let next = reconcilePublicPage(page.posts, readRevision: readRevision, prependOwn: false)
            forYou = ownRecommendation(publications.publicPage(forYou + next, prependOwn: true))
            forYouCursor = page.nextCursor
            hasReachedEndOfForYou = page.nextCursor == nil
        } catch {
            guard connectionGeneration == generation else { return }
            showFailure(error)
        }
    }

    /// "Not interested", and taking it back.
    ///
    /// Optimistic, unlike a repost: it changes nothing anybody else sees, and
    /// the line that replaces the card is also the way to undo it.
    func setNotInterested(_ notInterested: Bool, post: FeedPost) async {
        await setDismissal(.notInterested, notInterested, post: post)
    }

    /// "Fewer like this", and taking it back. Optimistic, like "not
    /// interested", and drawn the same way.
    func setFewerLikeThis(_ fewer: Bool, post: FeedPost) async {
        await setDismissal(.fewerLikeThis, fewer, post: post)
    }

    /// "More like this", and taking it back. The card stays where it is:
    /// asking for more of something is no reason to lose it.
    func setMoreLikeThis(_ more: Bool, post: FeedPost) async {
        guard let repository else { return }
        let generation = connectionGeneration
        let wasWanted = wantedPostIDs.contains(post.id)
        if more {
            wantedPostIDs.insert(post.id)
        } else {
            wantedPostIDs.remove(post.id)
        }
        do {
            try await repository.setMoreLikeThis(more, postID: post.id)
        } catch {
            guard connectionGeneration == generation else { return }
            if wasWanted {
                wantedPostIDs.insert(post.id)
            } else {
                wantedPostIDs.remove(post.id)
            }
            showFailure(error)
        }
    }

    /// A post holds one choice on the server, so saying one here replaces
    /// "more like this" on it too.
    private func setDismissal(_ how: ForYouDismissal, _ on: Bool, post: FeedPost) async {
        guard let repository else { return }
        let generation = connectionGeneration
        let before = dismissals[post.id]
        let wasWanted = wantedPostIDs.contains(post.id)
        if on {
            dismissals[post.id] = how
            wantedPostIDs.remove(post.id)
        } else {
            dismissals[post.id] = nil
        }
        do {
            switch how {
            case .notInterested:
                try await repository.setNotInterested(on, postID: post.id)
            case .fewerLikeThis:
                try await repository.setFewerLikeThis(on, postID: post.id)
            }
        } catch {
            guard connectionGeneration == generation else { return }
            dismissals[post.id] = before
            if wasWanted { wantedPostIDs.insert(post.id) }
            showFailure(error)
        }
    }

    // MARK: - What was on screen

    /// The measuring: a clock per card on screen. See `AttentionMeter`.
    private var attention = AttentionMeter()
    /// Summaries of finished exposures, waiting to be sent.
    private var attentionQueue = AttentionQueue()
    /// The pending send, so a burst of cards leaving the screen becomes one
    /// request rather than one each.
    private var impressionFlush: Task<Void, Never>?
    private var isSendingAttention = false

    /// Monotonic, so a wall clock set back mid-scroll cannot shorten a dwell.
    private var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// A card is at least sixty percent on screen. `clipMilliseconds` is the
    /// length of its clip when it has one a reader can play.
    func impressionShown(_ postID: Int, surface: String = "for_you", clipMilliseconds: Int? = nil) {
        attention.shown(postID, surface: surface, at: uptime)
        if let clipMilliseconds {
            attention.hasClip(postID, durationMilliseconds: clipMilliseconds)
        }
    }

    /// It is not any more: one exposure, summed up and queued.
    func impressionHidden(_ postID: Int) {
        guard let summary = attention.hidden(postID, at: uptime) else { return }
        attentionQueue.add(summary)
        if attentionQueue.hasFullBatch {
            Task { await flushImpressions() }
        } else {
            scheduleImpressionFlush()
        }
    }

    /// The app came to the front or left it. Clocks stop while it is away.
    func attentionAppActive(_ active: Bool) {
        attention.appBecameActive(active, at: uptime)
    }

    /// A sheet or another screen went over the feed, or came off it.
    func attentionFeedCovered(_ covered: Bool) {
        attention.feedCovered(covered, at: uptime)
    }

    /// The reader opened, or closed, a post's workout or recipe.
    func attentionAttachment(postID: Int, isOpen: Bool) {
        if isOpen {
            attention.attachmentOpened(postID, at: uptime)
        } else {
            attention.attachmentClosed(postID, at: uptime)
        }
    }

    /// What a post's player is doing, as it does it.
    func attentionPlayback(postID: Int, _ event: PlaybackEvent) {
        let now = uptime
        switch event {
        case .playing(let position):
            attention.playing(true, postID: postID, positionMilliseconds: position, at: now)
        case .notPlaying(let position):
            attention.playing(false, postID: postID, positionMilliseconds: position, at: now)
        case .progress(let position):
            attention.progress(postID, positionMilliseconds: position, at: now)
        case .seeked(let position):
            attention.seeked(postID, toMilliseconds: position, at: now)
        case .ended:
            attention.ended(postID, at: now)
        case .failed:
            attention.failed(postID, at: now)
        }
    }

    enum PlaybackEvent {
        /// Frames are moving, from this position in the clip.
        case playing(Double)
        /// Paused or buffering, at this position.
        case notPlaying(Double)
        case progress(Double)
        case seeked(Double)
        case ended
        case failed
    }

    /// Ends every open exposure and sends everything: the feed is leaving
    /// the screen, or the app is going to the background.
    func finishImpressions() async {
        for summary in attention.hideAll(at: uptime) {
            attentionQueue.add(summary)
        }
        await flushImpressions()
    }

    /// Sends what is queued, now.
    func flushImpressions() async {
        impressionFlush?.cancel()
        impressionFlush = nil
        await sendImpressions()
    }

    private func scheduleImpressionFlush() {
        guard impressionFlush == nil, !attentionQueue.isEmpty else { return }
        impressionFlush = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard let self, !Task.isCancelled else { return }
            self.impressionFlush = nil
            await self.sendImpressions()
        }
    }

    private func sendImpressions() async {
        guard let repository else {
            attentionQueue.reset()
            return
        }
        // One sender at a time: two would each take the same unacknowledged
        // batch. The server would recognise the repeat, but it is a wasted
        // request every time a flush and the timer coincide.
        guard !isSendingAttention else { return }
        isSendingAttention = true
        defer { isSendingAttention = false }
        let generation = connectionGeneration
        while let batch = attentionQueue.nextBatch() {
            do {
                // Measurement is its own switch. Off, the same exposures go
                // as the plain view events the app sent before it existed.
                try await repository.recordAttention(batch, measured: SocialFeedExperience.measures)
                guard connectionGeneration == generation else { return }
                attentionQueue.acknowledge(batch.id)
            } catch APIServiceError.undocumentedStatus(let status)
                where (400..<500).contains(status) && ![401, 408, 429].contains(status) {
                // Refused as it stands: sending it again would be refused
                // again, and it must not hold up what is behind it.
                guard connectionGeneration == generation else { return }
                attentionQueue.discard(batch.id)
            } catch {
                // No answer. The batch keeps its id and goes again with the
                // next flush; the server adds it once however many arrive.
                guard connectionGeneration == generation else { return }
                scheduleImpressionFlush()
                return
            }
        }
    }

    // MARK: - Tuning For You

    /// What For You has picked up and what the reader chose. Nil until the
    /// tuning sheet first asks.
    private(set) var forYouPreferences: ForYouPreferences?
    private(set) var isSavingForYouPreferences = false
    /// Said inside the sheet rather than on the feed, which the sheet covers.
    private(set) var forYouPreferencesError: String?
    /// Set when a choice was saved, so the feed ranks again once the sheet
    /// has closed rather than leaving the old page under it.
    private(set) var forYouNeedsReranking = false

    func loadForYouPreferences() async {
        guard let repository else { return }
        let generation = connectionGeneration
        forYouPreferencesError = nil
        do {
            let loaded = try await repository.forYouPreferences()
            guard connectionGeneration == generation else { return }
            forYouPreferences = loaded
        } catch {
            guard connectionGeneration == generation else { return }
            forYouPreferencesError = error.userFacingMessage
        }
    }

    func setPersonalized(_ personalized: Bool) async {
        await saveForYouPreferences { repository in
            try await repository.updateForYouPreferences(personalized: personalized)
        }
    }

    /// Hides a topic or shows it again. The whole list is sent, as the
    /// server wants it. Hiding an added interest takes it off the added
    /// list in the same change: a topic is one or the other, never both.
    func setTopic(_ topic: String, hidden: Bool) async {
        guard let current = forYouPreferences else { return }
        var topics = current.hiddenTopics.filter { $0 != topic }
        if hidden { topics.append(topic) }
        let added: [String]? = hidden && current.isAdded(topic)
            ? current.addedTopics.filter { $0 != topic }
            : nil
        await saveForYouPreferences { repository in
            try await repository.updateForYouPreferences(hiddenTopics: topics, addedTopics: added)
        }
    }

    /// Adds an interest of the reader's own, or takes it off. Adding a
    /// hidden topic shows it again in the same change.
    func setInterest(_ topic: String, added: Bool) async {
        guard let current = forYouPreferences else { return }
        var topics = current.addedTopics.filter { $0 != topic }
        if added { topics.append(topic) }
        let hidden: [String]? = added && current.isHidden(topic)
            ? current.hiddenTopics.filter { $0 != topic }
            : nil
        await saveForYouPreferences { repository in
            try await repository.updateForYouPreferences(hiddenTopics: hidden, addedTopics: topics)
        }
    }

    /// Starts For You fresh. Returns whether it worked, for the sheet to say.
    @discardableResult
    func startForYouFresh() async -> Bool {
        await saveForYouPreferences { repository in
            try await repository.startForYouFresh()
        }
    }

    @discardableResult
    private func saveForYouPreferences(
        _ change: (SocialAPIRepository) async throws -> ForYouPreferences
    ) async -> Bool {
        guard let repository, !isSavingForYouPreferences else { return false }
        let generation = connectionGeneration
        isSavingForYouPreferences = true
        forYouPreferencesError = nil
        defer { if connectionGeneration == generation { isSavingForYouPreferences = false } }
        do {
            let saved = try await change(repository)
            guard connectionGeneration == generation else { return false }
            forYouPreferences = saved
            forYouNeedsReranking = true
            return true
        } catch {
            guard connectionGeneration == generation else { return false }
            forYouPreferencesError = error.userFacingMessage
            return false
        }
    }

    // MARK: - People to follow

    /// Who the server suggests, each with why. Shown on Discover.
    private(set) var suggestedPeople: [SuggestedPerson] = []
    private(set) var hasLoadedSuggestions = false
    /// People dismissed here, drawn as a line with an undo.
    private(set) var dismissedSuggestionIDs: Set<Int> = []

    func loadSuggestedPeople() async {
        guard let repository else { return }
        let generation = connectionGeneration
        // Quietly. Suggestions are a bonus on top of Discover, and a failure
        // to fetch them is not worth a message across the posts below.
        guard let loaded = try? await repository.suggestedPeople(limit: 8),
              connectionGeneration == generation
        else { return }
        suggestedPeople = loaded
        dismissedSuggestionIDs = []
        hasLoadedSuggestions = true
    }

    func setSuggestionDismissed(_ dismissed: Bool, person: SuggestedPerson) async {
        guard let repository else { return }
        let generation = connectionGeneration
        if dismissed {
            dismissedSuggestionIDs.insert(person.id)
        } else {
            dismissedSuggestionIDs.remove(person.id)
        }
        do {
            try await repository.setSuggestionDismissed(dismissed, userID: person.id)
        } catch {
            guard connectionGeneration == generation else { return }
            if dismissed {
                dismissedSuggestionIDs.remove(person.id)
            } else {
                dismissedSuggestionIDs.insert(person.id)
            }
            showFailure(error)
        }
    }

    // MARK: - Discover

    /// Posts by people the reader does **not** follow. Kept apart from `feed`
    /// because they answer different questions and a reader switching tabs
    /// should not have to wait for the other one to reload.
    ///
    /// Narrowed by the server rather than here — see
    /// `allPosts(matching:fromFollowing:limitPages:)` for why a capped list
    /// cannot be filtered after the fact.
    private(set) var discoverPosts: [FeedPost] = []
    private(set) var isLoadingDiscover = false
    private(set) var discoverNextCursor: String?
    private(set) var isLoadingMoreDiscover = false

    private var discoverReadID = UUID()
    private(set) var hasLoadedDiscover = false

    func loadDiscover() async {
        guard let repository, !isLoadingDiscover else { return }
        let generation = connectionGeneration
        let readRevision = publications.revision
        discoverReadID = UUID()
        let readID = discoverReadID
        isLoadingMoreDiscover = false
        isLoadingDiscover = true
        defer { if connectionGeneration == generation, readID == discoverReadID { isLoadingDiscover = false } }

        do {
            let page = try await repository.discover()
            try Task.checkCancellation()
            guard connectionGeneration == generation, readID == discoverReadID else { return }
            discoverNextCursor = page.nextCursor
            hasLoadedDiscover = true
            discoverPosts = reconcilePublicPage(page.posts, readRevision: readRevision, prependOwn: false)
        } catch {
            guard connectionGeneration == generation, readID == discoverReadID else { return }
            if !Task.isCancelled { showFailure(error) }
        }
    }

    func loadMoreDiscover() async {
        guard let repository, let cursor = discoverNextCursor, !isLoadingMoreDiscover, !isLoadingDiscover else { return }
        let generation = connectionGeneration
        let readRevision = publications.revision
        let readID = discoverReadID
        isLoadingMoreDiscover = true
        defer { if connectionGeneration == generation, readID == discoverReadID { isLoadingMoreDiscover = false } }

        do {
            await flushImpressions()
            try Task.checkCancellation()
            let page = try await repository.discover(after: cursor)
            try Task.checkCancellation()
            guard connectionGeneration == generation, readID == discoverReadID else { return }
            discoverNextCursor = page.nextCursor
            let newPosts = reconcilePublicPage(page.posts, readRevision: readRevision, prependOwn: false)
            discoverPosts = publications.publicPage(discoverPosts + newPosts, prependOwn: false)
                .filter(canAppearInSharedFeed)
            if page.nextCursor == cursor { discoverNextCursor = nil }
        } catch APIServiceError.undocumentedStatus(400) {
            guard connectionGeneration == generation, readID == discoverReadID else { return }
            discoverNextCursor = nil
            hasLoadedDiscover = false
            showFailure(APIServiceError.undocumentedStatus(400))
        } catch {
            guard connectionGeneration == generation, readID == discoverReadID else { return }
            if !Task.isCancelled { showFailure(error) }
        }
    }

    private(set) var bookmarksEnabled = false
    private(set) var savedMedia: [FeedPost] = []
    private(set) var savedMediaCursor: String?
    private(set) var loadingSavedMedia = false
    private(set) var pendingBookmarks: Set<Int> = []
    private var savedMediaReadID = UUID()

    func loadSavedMedia(more: Bool = false) async {
        guard let repository, bookmarksEnabled, !loadingSavedMedia,
              !more || savedMediaCursor != nil else { return }
        let cursor = more ? savedMediaCursor : nil
        let revision = publications.revision
        let readID = UUID()
        savedMediaReadID = readID
        loadingSavedMedia = true
        defer { if readID == savedMediaReadID { loadingSavedMedia = false } }
        do {
            let page = try await repository.savedMedia(after: cursor)
            guard readID == savedMediaReadID, !Task.isCancelled else { return }
            let rows = reconcilePublicPage(page.posts, readRevision: revision, prependOwn: false)
            savedMedia = publications.publicPage((more ? savedMedia : []) + rows, prependOwn: false)
                .filter(canAppearInSharedFeed)
            savedMediaCursor = page.nextCursor == cursor ? nil : page.nextCursor
        } catch {
            if readID == savedMediaReadID && !Task.isCancelled { showFailure(error) }
        }
    }

    func toggleBookmark(_ post: FeedPost) async {
        let id = post.id
        guard let repository, bookmarksEnabled, post.kind == .media, !post.viewerIsAuthor,
              post.isPublished, pendingBookmarks.insert(id).inserted else { return }
        let generation = connectionGeneration
        let saved = !post.viewerBookmarked
        defer { if generation == connectionGeneration { pendingBookmarks.remove(id) } }
        do {
            try await repository.setBookmark(saved, postID: id)
            guard generation == connectionGeneration, bookmarksEnabled else { return }
            savedMediaReadID = UUID()
            loadingSavedMedia = false
            updateOriginal(id) { $0.viewerBookmarked = saved }
            if !saved { savedMedia.removeAll { $0.id == id } }
        } catch {
            if generation == connectionGeneration { showFailure(error) }
        }
    }

    // MARK: - Search

    /// What the server was last asked for. Empty means the tab is showing
    /// Discover itself rather than results.
    private(set) var searchQuery = ""
    private(set) var searchedPeople: [PostAuthor] = []
    private(set) var searchedPosts: [FeedPost] = []
    private(set) var isSearching = false
    private(set) var searchErrorMessage: String?
    private var searchRequestID = UUID()

    /// Ask the server who and what matches.
    ///
    /// Both halves are awaited together rather than separately: they are one
    /// answer to one question, and letting them land independently draws a
    /// list of people over an empty set of posts for however long the slower
    /// request takes.
    func search(_ query: String) async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let repository, !trimmed.isEmpty else {
            clearSearch()
            return
        }

        let generation = connectionGeneration
        let requestID = UUID()
        searchRequestID = requestID
        let readRevision = publications.revision
        searchQuery = trimmed
        isSearching = true
        searchErrorMessage = nil
        searchedPeople = []
        searchedPosts = []
        // Query text alone is not a fence: A → B → A can finish out of order.
        defer {
            if connectionGeneration == generation, searchRequestID == requestID {
                isSearching = false
            }
        }

        do {
            async let people = repository.people(matching: trimmed)
            // Fewer pages than Discover pulls. Somebody searching is looking
            // for one thing, and reading five pages to show the first few
            // matches spends the request budget on results nobody scrolls to.
            async let posts = repository.allPosts(matching: trimmed, limitPages: 2)
            let found = try await (people, posts)
            guard connectionGeneration == generation, searchRequestID == requestID, !Task.isCancelled else { return }
            searchedPeople = found.0.filter { !locallyBlockedAuthorIDs.contains($0.id) }
            searchedPosts = reconcileAuthorVisiblePage(found.1, readRevision: readRevision)
        } catch {
            guard connectionGeneration == generation, searchRequestID == requestID,
                  !Task.isCancelled, !error.isCancellation else { return }
            searchErrorMessage = error.userFacingMessage
        }
    }

    func clearSearch() {
        searchRequestID = UUID()
        searchQuery = ""
        searchErrorMessage = nil
        searchedPeople = []
        searchedPosts = []
        isSearching = false
    }

    // MARK: - One person's posts

    /// Posts by author, for a profile page. Held here rather than in the
    /// profile store so a like made on a profile is the same like the feed
    /// shows, and the counts cannot drift apart.
    private(set) var authorPosts: [Int: [FeedPost]] = [:]
    private(set) var loadingPostsFor: Set<Int> = []

    func posts(byAuthor authorID: Int) -> [FeedPost] {
        authorPosts[authorID] ?? []
    }

    func isLoadingPosts(byAuthor authorID: Int) -> Bool {
        loadingPostsFor.contains(authorID)
    }

    func loadPosts(byAuthor authorID: Int) async {
        guard let repository else { return }
        let generation = connectionGeneration
        let readRevision = publications.revision
        loadingPostsFor.insert(authorID)
        defer {
            if connectionGeneration == generation {
                loadingPostsFor.remove(authorID)
            }
        }

        do {
            let loaded = try await repository.posts(byAuthor: authorID)
            guard connectionGeneration == generation else { return }
            for post in loaded { observePublication(post, readRevision: readRevision) }
            synchronizePublications()
            authorPosts[authorID] = publications.authorPage(loaded, matches: { $0.author.id == authorID })
                .filter(canAppearInAuthorVisibleSurface)
        } catch {
            guard connectionGeneration == generation else { return }
            showFailure(error)
        }
    }

    // MARK: - Taking a workout for yourself

    /// What the last save produced, for a message the reader can dismiss.
    var lastSavedWorkout: SavedWorkoutOutcome?
    var lastSavedMeal: SavedMealOutcome?

    /// Called after a post's workout or meal has been copied into the
    /// reader's own.
    ///
    /// The copy lands in a list this store does not hold: workouts belong to
    /// the workout store, saved meals to the food store. Neither was told,
    /// so a workout saved from a post was on the server and absent from
    /// Saved workouts until the app was next launched -- which reads as the
    /// save having silently failed.
    ///
    /// Says what changed and lets whoever owns the list go and read it,
    /// rather than reaching across into another store. Same shape as
    /// CycleStore.onCalendarChanged.
    var onSavedWorkoutsChanged: (@MainActor (Int, Date?) async -> String?)?
    var onSavedMealsChanged: (@MainActor (Int?) async -> Void)?
    private(set) var savedWorkoutIDs: [Int: Int] = [:]
    private(set) var saveErrors: [Int: String] = [:]
    /// What to say after reporting or blocking. Cleared on a tap, like the
    /// save notices beside it.
    var lastModerationMessage: String?
    /// Everyone this reader has blocked, for the screen that lifts them.
    private(set) var blockedPeople: [BlockedPerson] = []
    private(set) var isLoadingBlocks = false
    private var savingMealFor: Set<Int> = []
    private(set) var savingWorkoutFor: Set<Int> = []

    func isSavingWorkout(from postID: Int) -> Bool {
        savingWorkoutFor.contains(postID)
    }

    func isSavingMeal(from postID: Int) -> Bool {
        savingMealFor.contains(postID)
    }

    /// Copies a posted meal into the reader's own saved meals.
    ///
    /// Not optimistic and not silent, for the same reason as the workout: the
    /// name it lands under is not always the one on the post, and only the
    /// server knows which.
    func saveMeal(from post: FeedPost, viewerID: Int?, cookbookID: Int) async -> Bool {
        guard post.offersMealToSave(viewerID: viewerID), let repository, !savingMealFor.contains(post.attachmentID) else { return false }
        let generation = connectionGeneration
        saveErrors[post.attachmentID] = nil
        savingMealFor.insert(post.attachmentID)
        defer {
            if connectionGeneration == generation {
                savingMealFor.remove(post.attachmentID)
            }
        }

        do {
            let outcome = try await repository.saveMeal(fromPost: post.attachmentID, cookbookID: cookbookID)
            guard connectionGeneration == generation else { return false }
            updateOriginal(post.attachmentID) { $0.viewerHasSaved = true }
            await onSavedMealsChanged?(outcome.wasAlreadySaved ? nil : cookbookID)
            guard generation == connectionGeneration else { return false }
            lastSavedWorkout = nil
            lastSavedMeal = outcome
            return true
        } catch {
            guard connectionGeneration == generation else { return false }
            saveErrors[post.attachmentID] = error.userFacingMessage
            return false
        }
    }

    func loadCookbook(postID: Int) async -> PublishedCookbook? {
        guard let repository else { return nil }
        let generation = connectionGeneration
        do {
            let cookbook = try await repository.cookbook(postID: postID)
            guard connectionGeneration == generation else { return nil }
            return cookbook
        } catch {
            guard connectionGeneration == generation else { return nil }
            showFailure(error)
            return nil
        }
    }

    func saveCookbook(from post: FeedPost) async -> Bool {
        guard let repository, !savingMealFor.contains(post.attachmentID) else { return false }
        let generation = connectionGeneration
        saveErrors[post.attachmentID] = nil
        savingMealFor.insert(post.attachmentID)
        defer { if connectionGeneration == generation { savingMealFor.remove(post.attachmentID) } }
        do {
            _ = try await repository.saveCookbook(postID: post.attachmentID)
            guard generation == connectionGeneration else { return false }
            updateOriginal(post.attachmentID) { $0.viewerHasSaved = true }
            await onSavedMealsChanged?(nil)
            return generation == connectionGeneration
        } catch {
            guard generation == connectionGeneration else { return false }
            showFailure(error)
            return false
        }
    }

    /// Reports a post.
    ///
    /// Says nearly the same thing whether or not it had already been reported:
    /// someone who pressed it twice wants to know it worked, not to be told
    /// they were early.
    func report(
        _ post: FeedPost,
        reason: PostReportReason,
        detail: String
    ) async -> Bool {
        guard let repository else { return false }
        let generation = connectionGeneration
        do {
            let already = try await repository.report(
                postID: post.id,
                reason: reason,
                detail: detail
            )
            guard connectionGeneration == generation else { return false }
            lastModerationMessage = already
                ? String(localized: "A report for this reason has already been submitted.", bundle: .app, locale: .app)
                : String(localized: "Report received. Thank you for helping keep Rytivo safe.", bundle: .app, locale: .app)
            return true
        } catch {
            guard connectionGeneration == generation else { return false }
            showFailure(error)
            return false
        }
    }

    /// Blocks somebody, and takes their posts off the screen on the spot.
    ///
    /// The server drops the follows. Dropping what is already loaded is what
    /// stops the person just blocked sitting there until the next refresh.
    func block(_ author: PostAuthor) async {
        guard let repository else { return }
        let generation = connectionGeneration
        do {
            try await repository.block(userID: author.id)
            guard connectionGeneration == generation else { return }
            locallyBlockedAuthorIDs.insert(author.id)
            // An actor and the author of a replied-to post can be different
            // people. Drop all cached previews and fence in-flight responses
            // until the server re-evaluates visibility for this account.
            clearNotificationState()
            RemoteImageCache.shared.clear()
            feed.removeAll { $0.displayed.author.id == author.id }
            forYou.removeAll { $0.displayed.author.id == author.id }
            discoverPosts.removeAll { $0.displayed.author.id == author.id }
            savedMedia.removeAll { $0.author.id == author.id }
            suggestedPeople.removeAll { $0.id == author.id }
            // Search results too, and for the same reason. Blocking somebody
            // found by searching for them leaves their row directly under the
            // box that found it, and the server will not return them again —
            // so without this the only thing still showing them is the screen
            // the block was made from.
            searchedPeople.removeAll { $0.id == author.id }
            searchedPosts.removeAll { $0.displayed.author.id == author.id }
            lastModerationMessage =
                String(localized: "Blocked \(author.displayName). You will not see each other's posts.", bundle: .app, locale: .app)
            await refreshUnreadNotificationCount()
        } catch {
            guard connectionGeneration == generation else { return }
            showFailure(error)
        }
    }

    func reportComment(_ comment: PostComment, reason: PostReportReason, detail: String) async -> Bool {
        guard let repository else { return false }
        let generation = connectionGeneration
        do {
            try await repository.reportComment(commentID: comment.id, reason: reason, detail: detail)
            guard connectionGeneration == generation else { return false }
            lastModerationMessage = String(localized: "Thanks. Your comment report was sent to our moderators.", bundle: .app, locale: .app)
            return true
        } catch {
            guard connectionGeneration == generation else { return false }
            showFailure(error)
            return false
        }
    }

    func loadBlocks() async {
        guard let repository else { return }
        let generation = connectionGeneration
        isLoadingBlocks = true
        defer { if connectionGeneration == generation { isLoadingBlocks = false } }
        do {
            let loaded = try await repository.blocks()
            guard connectionGeneration == generation else { return }
            blockedPeople = loaded
        } catch {
            guard connectionGeneration == generation else { return }
            showFailure(error)
        }
    }

    /// Lifts a block. The feed is not refilled here: what they posted while
    /// blocked is not news, and it arrives on the next refresh anyway.
    func unblock(_ blocked: BlockedPerson) async {
        guard let repository else { return }
        let generation = connectionGeneration
        do {
            try await repository.unblock(blockID: blocked.id)
            guard connectionGeneration == generation else { return }
            locallyBlockedAuthorIDs.remove(blocked.person.id)
            blockedPeople.removeAll { $0.id == blocked.id }
        } catch {
            guard connectionGeneration == generation else { return }
            showFailure(error)
        }
    }

    /// A saved copy may have been deleted from the library sheet. Check
    /// only this post rather than reloading and re-ranking the whole feed.
    func refreshAttachment(_ id: Int) async {
        guard let repository else { return }
        let generation = connectionGeneration
        guard let fresh = try? await repository.post(withID: id),
              generation == connectionGeneration, fresh.id == id,
              !savingWorkoutFor.contains(id), !savingMealFor.contains(id) else { return }
        updateOriginal(id) { $0.viewerHasSaved = fresh.viewerHasSaved }
        if !fresh.viewerHasSaved { savedWorkoutIDs[id] = nil }
    }

    /// The documented 200 replay is also the way to recover the template ID
    /// after relaunch. No lookup by title, author ID, or source session ID.
    func saveWorkout(from post: FeedPost, viewerID: Int?, on date: Date? = nil) async {
        let id = post.attachmentID
        guard post.offersWorkoutToSave(viewerID: viewerID), !savingWorkoutFor.contains(id) else { return }
        guard let repository, let onSavedWorkoutsChanged else {
            saveErrors[id] = SaveFailure.notConnected
            return
        }
        let generation = connectionGeneration
        savingWorkoutFor.insert(id)
        saveErrors[id] = nil
        defer { if connectionGeneration == generation { savingWorkoutFor.remove(id) } }
        do {
            let outcome = try await repository.saveWorkout(fromPost: id)
            guard connectionGeneration == generation else { return }
            savedWorkoutIDs[id] = outcome.workoutID
            updateOriginal(id) { $0.viewerHasSaved = true }
            let failure = await onSavedWorkoutsChanged(outcome.workoutID, date)
            guard connectionGeneration == generation else { return }
            saveErrors[id] = failure
            if failure == nil && date == nil {
                lastSavedMeal = nil
                lastSavedWorkout = outcome
            }
        } catch {
            guard connectionGeneration == generation else { return }
            saveErrors[id] = error.userFacingMessage
        }
    }

    // MARK: - Comments

    /// Threads by post, kept so returning to a post shows what was there while
    /// the fresh copy loads.
    private(set) var comments: [Int: [PostComment]] = [:]
    private var locallyBlockedAuthorIDs: Set<Int> = []
    private(set) var loadingCommentsFor: Set<Int> = []
    private(set) var isSendingComment = false
    private(set) var commentErrors: [Int: String] = [:]
    private var commentReads: [Int: UUID] = [:]

    func comments(for postID: Int) -> [PostComment] {
        (comments[postID] ?? []).filter { !locallyBlockedAuthorIDs.contains($0.author.id) }.map { comment in
            var filtered = comment
            filtered.replies.removeAll { locallyBlockedAuthorIDs.contains($0.author.id) }
            return filtered
        }
    }

    func isLoadingComments(for postID: Int) -> Bool {
        loadingCommentsFor.contains(postID)
    }

    func loadComments(for postID: Int) async {
        guard let repository else { return }
        let generation = connectionGeneration
        let read = UUID()
        commentReads[postID] = read
        commentErrors[postID] = nil
        loadingCommentsFor.insert(postID)
        defer {
            if connectionGeneration == generation, commentReads[postID] == read {
                loadingCommentsFor.remove(postID)
                commentReads[postID] = nil
            }
        }
        do {
            let loaded = try await repository.comments(forPost: postID)
            guard connectionGeneration == generation, commentReads[postID] == read else { return }
            comments[postID] = loaded
            apply(to: postID) { $0.commentCount = loaded.reduce(0) { $0 + $1.totalCount } }
        } catch {
            guard connectionGeneration == generation, commentReads[postID] == read else { return }
            commentErrors[postID] = error.userFacingMessage
        }
    }

    /// A successful send must not restore the draft if the subsequent
    /// thread read fails, or if some other action had an unrelated error.
    func addComment(_ draft: CommentDraft, toPost postID: Int) async -> Bool {
        guard let repository, !isSendingComment, draft.isSendable else { return false }
        let generation = connectionGeneration
        isSendingComment = true
        commentErrors[postID] = nil
        defer { if connectionGeneration == generation { isSendingComment = false } }
        do {
            try await repository.addComment(
                draft.body.trimmingCharacters(in: .whitespacesAndNewlines),
                toPost: postID,
                replyingTo: draft.replyingTo?.id
            )
            guard connectionGeneration == generation else { return false }
            await loadComments(for: postID)
            return connectionGeneration == generation
        } catch {
            guard connectionGeneration == generation else { return false }
            commentErrors[postID] = error.userFacingMessage
            return false
        }
    }

    func deleteComment(_ comment: PostComment) async {
        guard let repository else { return }
        let generation = connectionGeneration
        do {
            try await repository.deleteComment(comment.id)
            guard connectionGeneration == generation else { return }
            await loadComments(for: comment.postID)
        } catch {
            guard connectionGeneration == generation else { return }
            commentErrors[comment.postID] = error.userFacingMessage
        }
    }

    // MARK: - Keeping the feed in step

    func consumePublicationReceipt(id: UUID) {
        guard publicationReceipt?.id == id else { return }
        publicationReceipt = nil
    }

    private func isSharedPublication(_ post: FeedPost) -> Bool {
        SocialPublicationEligibility.shared(approved: post.isPublished, publishedAt: post.publishedAt,
                                            isPrivate: post.visibility == .privateToMe, videoStatus: post.video?.status)
    }

    private func canAppearInSharedFeed(_ post: FeedPost) -> Bool {
        isSharedPublication(post)
            && !locallyBlockedAuthorIDs.contains(post.author.id)
            && !locallyBlockedAuthorIDs.contains(post.displayed.author.id)
            && !publications.isUnavailable(post.id)
            && !(post.repostOf.map { publications.isUnavailable($0.id) } ?? false)
    }

    private func canAppearInAuthorVisibleSurface(_ post: FeedPost) -> Bool {
        !locallyBlockedAuthorIDs.contains(post.author.id)
            && !locallyBlockedAuthorIDs.contains(post.displayed.author.id)
            && !publications.isDeleted(post.id)
            && !(post.repostOf.map { publications.isUnavailable($0.id) } ?? false)
            && (post.viewerIsAuthor || canAppearInSharedFeed(post))
    }

    private func ownRecommendation(_ posts: [FeedPost]) -> [FeedPost] {
        let reasons = Dictionary(forYou.compactMap { post in
            post.recommendation.map { (post.id, $0) }
        }, uniquingKeysWith: { first, _ in first })
        return posts.map { post in
            var post = post
            if post.recommendation == nil { post.recommendation = reasons[post.id] }
            if post.viewerIsAuthor, post.recommendation == nil {
                post.recommendation = .init(reason: "own", label: String(localized: "Your post", bundle: .app, locale: .app))
            }
            return post
        }
    }

    private func reconcilePublicPage(_ posts: [FeedPost], readRevision: UInt64, prependOwn: Bool) -> [FeedPost] {
        for post in posts { observePublication(post, readRevision: readRevision) }
        synchronizePublications()
        return publications.publicPage(posts, prependOwn: prependOwn).filter(canAppearInSharedFeed)
    }

    private func reconcileAuthorVisiblePage(_ posts: [FeedPost], readRevision: UInt64) -> [FeedPost] {
        for post in posts { observePublication(post, readRevision: readRevision) }
        synchronizePublications()
        return publications.resolvedPage(posts).filter(canAppearInAuthorVisibleSurface)
    }

    @discardableResult
    private func observePublication(_ post: FeedPost, readRevision: UInt64? = nil) -> Bool {
        var snapshot = post
        snapshot.recommendation = nil // Ranking metadata belongs to its destination feed.
        let observation = publications.observe(
            snapshot, isOwn: post.viewerIsAuthor, eligible: isSharedPublication(post),
            expiresAt: (post.publishedAt ?? post.createdAt).addingTimeInterval(24 * 60 * 60),
            readRevision: readRevision
        )
        guard observation.accepted else { return false }
        if lastPosted?.id == post.id {
            lastPosted = post
            lastModerationMessage = post.publicationMessage
        }
        if !canAppearInSharedFeed(post), publicationReceipt?.postID == post.id { publicationReceipt = nil }
        if observation.announcePublication, canAppearInSharedFeed(post) {
            publicationReceipt = .init(postID: post.id)
        }
        return true
    }

    private func synchronizePublications() {
        feed = publications.publicPage(feed, prependOwn: true).filter(canAppearInSharedFeed)
        forYou = ownRecommendation(publications.publicPage(forYou, prependOwn: true).filter(canAppearInSharedFeed))
        discoverPosts = publications.publicPage(discoverPosts, prependOwn: false).filter(canAppearInSharedFeed)
        savedMedia = publications.publicPage(savedMedia, prependOwn: false).filter(canAppearInSharedFeed)
        searchedPosts = publications.resolvedPage(searchedPosts).filter(canAppearInAuthorVisibleSurface)
        let opened = publications.resolvedPage(Array(openedPosts.values)).filter(canAppearInAuthorVisibleSurface)
        openedPosts = Dictionary(uniqueKeysWithValues: opened.map { ($0.id, $0) })
        for authorID in Array(authorPosts.keys) {
            authorPosts[authorID] = publications.resolvedPage(authorPosts[authorID] ?? [])
                .filter(canAppearInAuthorVisibleSurface)
        }
    }

    /// Status reads are bounded and occur only during user/foreground refresh,
    /// not on a timer. Approval can arrive while no detail/video view is open.
    private func refreshPendingPublications(using repository: SocialAPIRepository, generation: UUID) async {
        guard !isRefreshingPublicationStatuses else { return }
        isRefreshingPublicationStatuses = true
        defer { if connectionGeneration == generation { isRefreshingPublicationStatuses = false } }
        let pending = publications.pendingSubmissions
            .filter {
                $0.viewerIsAuthor && SocialPublicationEligibility.shouldRefresh(
                    moderationStatus: $0.moderationStatus, publishedAt: $0.publishedAt,
                    isPrivate: $0.visibility == .privateToMe, videoStatus: $0.video?.status,
                    videoProcessingState: $0.video?.processingState)
            }.prefix(5)
        for post in pending {
            guard connectionGeneration == generation, !Task.isCancelled else { return }
            publications.markStatusChecked(id: post.id)
            let readRevision = publications.revision
            do {
                let updated = try await repository.post(withID: post.id)
                guard connectionGeneration == generation, !Task.isCancelled else { return }
                replace(updated, readRevision: readRevision)
            } catch {
                // Keep the last confirmed private status and let the feed
                // refresh proceed. A later refresh can retry the status read.
                guard connectionGeneration == generation, !Task.isCancelled else { return }
            }
        }
    }

    /// Called when Social returns to the foreground or the composer closes.
    /// It rechecks only known pending submissions and does not start a timer.
    func refreshPublicationStatuses() async {
        guard let repository else { return }
        await refreshPendingPublications(using: repository, generation: connectionGeneration)
    }

    private func removePost(id: Int) {
        publications.remove(id: id)
        let removes: (FeedPost) -> Bool = { $0.id == id || $0.repostOf?.id == id }
        feed.removeAll(where: removes)
        forYou.removeAll(where: removes)
        discoverPosts.removeAll(where: removes)
        savedMedia.removeAll(where: removes)
        searchedPosts.removeAll(where: removes)
        openedPosts = openedPosts.filter { !removes($0.value) }
        for authorID in Array(authorPosts.keys) { authorPosts[authorID]?.removeAll(where: removes) }
        comments[id] = nil
        dismissals[id] = nil
        wantedPostIDs.remove(id)
        if lastPosted?.id == id { lastPosted = nil; lastModerationMessage = nil }
        if publicationReceipt?.postID == id { publicationReceipt = nil }
    }

    private func apply(to postID: Int, _ change: (inout FeedPost) -> Void) {
        if let index = feed.firstIndex(where: { $0.id == postID }) {
            change(&feed[index])
        }
        // For You holds its own copy too, for the same reason Discover does.
        if let index = forYou.firstIndex(where: { $0.id == postID }) {
            change(&forYou[index])
        }
        // Discover holds its own list, so a card looked at there is a
        // different copy from the one in the feed. Missing it meant liking,
        // reposting or saving from that tab changed nothing on screen: the
        // server was told and the card carried on saying Save.
        if let index = discoverPosts.firstIndex(where: { $0.id == postID }) {
            change(&discoverPosts[index])
        }
        if let index = searchedPosts.firstIndex(where: { $0.id == postID }) {
            change(&searchedPosts[index])
        }
        // A post opened from outside the feed is held here instead, and a like
        // made on its page has to show there too.
        if var opened = openedPosts[postID] {
            change(&opened)
            openedPosts[postID] = opened
        }
        // And on a profile, which is a third place the same post is drawn.
        for author in authorPosts.keys {
            guard let index = authorPosts[author]?.firstIndex(where: { $0.id == postID })
            else { continue }
            change(&authorPosts[author]![index])
        }
        publications.mutate(where: { $0.id == postID }, change)
    }

    private func applyToAuthor(_ authorID: Int, _ change: (inout FeedPost) -> Void) {
        for index in feed.indices where feed[index].author.id == authorID {
            change(&feed[index])
        }
        for index in forYou.indices where forYou[index].author.id == authorID {
            change(&forYou[index])
        }
        for index in discoverPosts.indices
        where discoverPosts[index].author.id == authorID {
            change(&discoverPosts[index])
        }
        for index in searchedPosts.indices where searchedPosts[index].author.id == authorID {
            change(&searchedPosts[index])
        }
        for id in openedPosts.keys where openedPosts[id]?.author.id == authorID {
            guard var post = openedPosts[id] else { continue }
            change(&post)
            openedPosts[id] = post
        }
        for author in authorPosts.keys {
            guard var posts = authorPosts[author] else { continue }
            for index in posts.indices where posts[index].author.id == authorID {
                change(&posts[index])
            }
            authorPosts[author] = posts
        }
        publications.mutate(where: { $0.author.id == authorID }, change)
    }

    /// Puts a server copy over every card showing that post — the post itself,
    /// and any repost of it, which carries the same figures underneath.
    @discardableResult
    private func replace(_ post: FeedPost, readRevision: UInt64? = nil) -> Bool {
        guard observePublication(post, readRevision: readRevision) else { return false }
        if !canAppearInSharedFeed(post) {
            feed.removeAll { $0.id == post.id || $0.repostOf?.id == post.id }
            forYou.removeAll { $0.id == post.id || $0.repostOf?.id == post.id }
            discoverPosts.removeAll { $0.id == post.id || $0.repostOf?.id == post.id }
            searchedPosts.removeAll { $0.id == post.id || $0.repostOf?.id == post.id }
            if publicationReceipt?.postID == post.id { publicationReceipt = nil }
            if !post.viewerIsAuthor {
                openedPosts[post.id] = nil
                for author in Array(authorPosts.keys) { authorPosts[author]?.removeAll { $0.id == post.id } }
            }
        }
        for index in feed.indices where feed[index].id == post.id {
            feed[index] = post
        }
        // Keeping the reason it was recommended for: the copy the server sent
        // back answers a like or a save, and knows nothing about For You.
        for index in forYou.indices where forYou[index].id == post.id {
            let recommendation = forYou[index].recommendation
            forYou[index] = post
            forYou[index].recommendation = recommendation
        }
        for index in discoverPosts.indices where discoverPosts[index].id == post.id {
            discoverPosts[index] = post
        }
        for index in searchedPosts.indices where searchedPosts[index].id == post.id {
            searchedPosts[index] = post
        }
        if openedPosts[post.id] != nil {
            openedPosts[post.id] = post
        }
        for author in authorPosts.keys {
            guard let index = authorPosts[author]?.firstIndex(where: { $0.id == post.id })
            else { continue }
            authorPosts[author]![index] = post
        }
        for index in feed.indices where feed[index].repostOf?.id == post.id {
            feed[index].repostOf?.video = post.video
            feed[index].likeCount = post.likeCount
            feed[index].commentCount = post.commentCount
            feed[index].repostCount = post.repostCount
        }
        for index in discoverPosts.indices
        where discoverPosts[index].repostOf?.id == post.id {
            discoverPosts[index].repostOf?.video = post.video
            discoverPosts[index].likeCount = post.likeCount
            discoverPosts[index].commentCount = post.commentCount
            discoverPosts[index].repostCount = post.repostCount
        }
        for index in forYou.indices where forYou[index].repostOf?.id == post.id {
            forYou[index].repostOf?.video = post.video
            forYou[index].likeCount = post.likeCount
            forYou[index].commentCount = post.commentCount
            forYou[index].repostCount = post.repostCount
        }
        for index in searchedPosts.indices where searchedPosts[index].repostOf?.id == post.id {
            searchedPosts[index].repostOf?.video = post.video
            searchedPosts[index].likeCount = post.likeCount
            searchedPosts[index].commentCount = post.commentCount
            searchedPosts[index].repostCount = post.repostCount
        }
        publications.mutate(where: { $0.repostOf?.id == post.id }) {
            $0.repostOf?.video = post.video
            $0.likeCount = post.likeCount
            $0.commentCount = post.commentCount
            $0.repostCount = post.repostCount
        }
        synchronizePublications()
        if post.viewerIsAuthor {
            authorPosts[post.author.id] = publications.authorPage(authorPosts[post.author.id] ?? [],
                                                                matches: { $0.author.id == post.author.id })
        }
        return true
    }

    /// Posts opened from somewhere the feed does not hold — a profile, a
    /// notification, a card that has since paged out.
    private(set) var openedPosts: [Int: FeedPost] = [:]

    /// The post as it currently stands, so a page opened from a card follows
    /// it as counts change rather than freezing a copy.
    func post(withID id: Int) -> FeedPost? {
        feed.first { $0.id == id }
            ?? forYou.first { $0.id == id }
            ?? discoverPosts.first { $0.id == id }
            ?? openedPosts[id]
    }

    // MARK: - Takes

    /// The takes of a post, as last read, by the post they answer.
    private(set) var takesByPost: [Int: [FeedPost]] = [:]
    private var takeCursors: [Int: String] = [:]
    private(set) var loadingTakesFor: Set<Int> = []
    private(set) var failedTakesFor: Set<Int> = []

    func hasMoreTakes(of postID: Int) -> Bool { takeCursors[postID] != nil }

    /// Reads the first page of a post's takes, or the next when `more`.
    func loadTakes(of postID: Int, more: Bool = false) async {
        guard let repository, !loadingTakesFor.contains(postID) else { return }
        let cursor = more ? takeCursors[postID] : nil
        if more, cursor == nil { return }
        let generation = connectionGeneration
        loadingTakesFor.insert(postID)
        failedTakesFor.remove(postID)
        defer { if connectionGeneration == generation { loadingTakesFor.remove(postID) } }
        do {
            let page = try await repository.takes(ofPost: postID, after: cursor)
            guard connectionGeneration == generation else { return }
            let shown = page.posts.filter { !locallyBlockedAuthorIDs.contains($0.author.id) }
            let known = more ? takesByPost[postID] ?? [] : []
            let ids = Set(known.map(\.id))
            takesByPost[postID] = known + shown.filter { !ids.contains($0.id) }
            takeCursors[postID] = page.nextCursor
        } catch {
            guard connectionGeneration == generation else { return }
            failedTakesFor.insert(postID)
        }
    }

    // MARK: - Details on demand

    /// Posts read whole because somebody opened their workout or recipe. A
    /// feed page carries summaries; the rows are fetched for the one post
    /// that was asked about, once, and kept while the account is connected.
    private(set) var detailedPosts: [Int: FeedPost] = [:]
    private(set) var loadingDetailsFor: Set<Int> = []
    /// Posts whose details could not be read, so the sheet can say so and
    /// offer to try again rather than spin.
    private(set) var failedDetailsFor: Set<Int> = []

    /// The post with its exercises or foods, when they are on hand: from the
    /// feed if the page carried them, otherwise from a read made for them.
    func detailed(_ post: FeedPost) -> FeedPost? {
        let shown = post.displayed
        if shown.workout?.detailsIncluded ?? shown.meal?.detailsIncluded ?? true { return post }
        return detailedPosts[shown.id]
    }

    /// The post as held, with the rows of its workout or recipe put in when
    /// they have been read. Everything else -- counts, whether the reader
    /// liked or saved it -- stays the live copy's, which is the one that
    /// changes as they tap.
    func withDetails(_ post: FeedPost) -> FeedPost {
        guard let full = detailedPosts[post.displayed.id]?.displayed else { return post }
        var merged = post
        if var original = merged.repostOf {
            original.workout = full.workout ?? original.workout
            original.meal = full.meal ?? original.meal
            merged.repostOf = original
        } else {
            merged.workout = full.workout ?? merged.workout
            merged.meal = full.meal ?? merged.meal
        }
        return merged
    }

    /// Reads a post's exercises or foods if they are not already on hand.
    func loadDetails(for post: FeedPost) async {
        let id = post.displayed.id
        guard let repository, detailed(post) == nil, !loadingDetailsFor.contains(id) else { return }
        let generation = connectionGeneration
        loadingDetailsFor.insert(id)
        failedDetailsFor.remove(id)
        defer { if connectionGeneration == generation { loadingDetailsFor.remove(id) } }
        do {
            let loaded = try await repository.post(withID: id)
            guard connectionGeneration == generation else { return }
            detailedPosts[id] = loaded
        } catch {
            guard connectionGeneration == generation else { return }
            failedDetailsFor.insert(id)
        }
    }

    /// Fetches a post the feed does not have. Does nothing when it does.
    func loadPost(id: Int) async {
        guard let repository, post(withID: id) == nil else { return }
        let generation = connectionGeneration
        let readRevision = publications.revision
        do {
            let loaded = try await repository.post(withID: id)
            guard connectionGeneration == generation else { return }
            guard replace(loaded, readRevision: readRevision), loaded.isPublished || loaded.viewerIsAuthor,
                  !locallyBlockedAuthorIDs.contains(loaded.displayed.author.id) else { return }
            openedPosts[id] = loaded
        } catch {
            guard connectionGeneration == generation else { return }
            showFailure(error)
        }
    }

    /// Dismisses whatever the last failure was.
    ///
    /// Clears the retry flag with it: leaving that set would put a "Try again"
    /// button in front of the *next* failure, whatever it turned out to be.
    func clearError() {
        errorMessage = nil
        errorIsRetryable = false
    }
}

#if DEBUG
extension SocialStore {
    /// A feed with something to like, something already liked, a repost, and a
    /// thread under one of them. The simulator has no second account, so this
    /// is the only way to see the states a real feed would show.
    static var preview: SocialStore {
        let store = SocialStore()
        let aaron = PostAuthor(
            id: 1, username: "aaron.pio", firstName: "Aaron",
            lastName: "Pio", photoURL: nil
        )
        let mara = PostAuthor(
            id: 2, username: "mara.k", firstName: "Mara",
            lastName: "Kelly", photoURL: nil
        )
        let push = PostWorkoutSnapshot(
            title: "Push Day",
            workoutType: "lifting",
            performedAt: Date().addingTimeInterval(-60 * 60 * 30),
            durationSeconds: 3_420,
            exerciseCount: 5,
            totalSetCount: 18,
            totalVolumeKg: 4_820,
            routeDistanceKm: nil,
            exercises: [
                PostExerciseLine(id: 1, name: "Bench Press", setCount: 4, topSetWeightKg: 100, topSetReps: 5),
                PostExerciseLine(id: 2, name: "Overhead Press", setCount: 4, topSetWeightKg: 60, topSetReps: 8),
                PostExerciseLine(id: 3, name: "Incline Dumbbell", setCount: 3, topSetWeightKg: 34, topSetReps: 10),
            ]
        )
        /// The same shape of session posted with the load held back: sets and
        /// reps survive, the weights and the volume do not.
        let quiet = PostWorkoutSnapshot(
            title: "Quiet Day",
            workoutType: "lifting",
            performedAt: Date().addingTimeInterval(-60 * 60 * 50),
            durationSeconds: 3_000,
            exerciseCount: 2,
            totalSetCount: 8,
            totalVolumeKg: nil,
            routeDistanceKm: nil,
            exercises: [
                PostExerciseLine(id: 4, name: "Bench Press", setCount: 4, topSetWeightKg: nil, topSetReps: 5),
                PostExerciseLine(id: 5, name: "Overhead Press", setCount: 4, topSetWeightKg: nil, topSetReps: 8),
            ]
        )
        let run = PostWorkoutSnapshot(
            title: "Morning Run",
            workoutType: "running",
            performedAt: Date().addingTimeInterval(-60 * 60 * 5),
            durationSeconds: 2_640,
            exerciseCount: 0,
            totalSetCount: 0,
            totalVolumeKg: nil,
            routeDistanceKm: 8.2,
            exercises: []
        )

        let original = FeedPost(
            id: 1, author: aaron, kind: .workout,
            caption: "Everything moved well today.",
            imageURL: nil, visibility: .publicToAll,
            createdAt: Date().addingTimeInterval(-60 * 60 * 30),
            viewerFollowsAuthor: true, sourceID: nil,
            workout: push, meal: nil, planner: nil,
            likeCount: 12, commentCount: 3, repostCount: 2,
            viewerHasLiked: true, viewerHasReposted: false,
            // Somebody else's, so it offers its workout.
            showsWeights: true, viewerIsAuthor: false, repostOf: nil
        )
        // A meal, so the meal card has any preview cover at all: it is a real
        // post kind, and until now it could only be looked at with a signed-in
        // account and a day's food behind it. Two items, because one would not
        // show what a list of them reads like in the title or underneath it.
        let lunch = PostMealSnapshot(
            name: "Meal 1",
            date: "2026-08-24",
            totalCalories: 800,
            totalProteinGrams: 50,
            totalCarbohydrateGrams: 120,
            totalFatGrams: 30,
            entries: [
                PostFoodLine(id: 1, name: "Chicken Bowl", servings: 1, totalCalories: 620),
                PostFoodLine(id: 2, name: "Greek Yoghurt", servings: 1, totalCalories: 180),
            ]
        )

        store.feed = [
            original,
            FeedPost(
                id: 5, author: aaron, kind: .meal,
                caption: "this my food",
                imageURL: nil, visibility: .publicToAll,
                createdAt: Date().addingTimeInterval(-60 * 60 * 26),
                viewerFollowsAuthor: true, sourceID: nil,
                workout: nil, meal: lunch, planner: nil,
                likeCount: 4, commentCount: 0, repostCount: 0,
                viewerHasLiked: false, viewerHasReposted: false, repostOf: nil
            ),
            // Weights held back. The rows read "4 × 5" with no load, there is
            // no "kg lifted" figure, and the workout is still worth saving.
            FeedPost(
                id: 4, author: mara, kind: .workout,
                caption: "Kept the numbers to myself today.",
                imageURL: nil, visibility: .publicToAll,
                createdAt: Date().addingTimeInterval(-60 * 60 * 50),
                viewerFollowsAuthor: true, sourceID: nil,
                workout: quiet, meal: nil, planner: nil,
                likeCount: 3, commentCount: 0, repostCount: 0,
                viewerHasLiked: false, viewerHasReposted: false,
                showsWeights: false, viewerIsAuthor: false, repostOf: nil
            ),
            FeedPost(
                id: 2, author: mara, kind: .workout, caption: "",
                imageURL: nil, visibility: .publicToAll,
                createdAt: Date().addingTimeInterval(-60 * 60 * 5),
                viewerFollowsAuthor: true, sourceID: nil,
                workout: run, meal: nil, planner: nil,
                likeCount: 0, commentCount: 0, repostCount: 0,
                viewerHasLiked: false, viewerHasReposted: false, repostOf: nil
            ),
            // A repost: Mara passing on Aaron's post. The card must credit
            // Aaron for the training and Mara for passing it on.
            FeedPost(
                id: 3, author: mara, kind: .repost, caption: "",
                imageURL: nil, visibility: .publicToAll,
                createdAt: Date().addingTimeInterval(-60 * 60 * 2),
                viewerFollowsAuthor: true, sourceID: nil,
                workout: nil, meal: nil, planner: nil,
                likeCount: 12, commentCount: 3, repostCount: 2,
                viewerHasLiked: true, viewerHasReposted: true,
                repostOf: RepostedPost(
                    id: 1, author: aaron, kind: .workout,
                    caption: "Everything moved well today.",
                    imageURL: nil,
                    createdAt: Date().addingTimeInterval(-60 * 60 * 30),
                    workout: push, meal: nil, planner: nil
                )
            ),
        ]
        let preview = ProcessInfo.processInfo.environment["REPBASE_SOCIAL_PREVIEW"]
        switch preview {
        case "photo":
            store.feed[0].imageURL = RemoteImageCache.shared.socialPreviewPhoto("TrainingStrength")
        case "video":
            let movie = URL.documentsDirectory.appendingPathComponent("preview.mp4")
            store.feed[0].video = PostVideoMedia(
                url: movie, thumbnailURL: RemoteImageCache.shared.socialPreviewPhoto("TrainingCombat"),
                status: "approved", processingState: "ready", width: 64, height: 48, durationMilliseconds: 3000
            )
            store.feed[0].kind = .media
            store.feed[0].workout = nil
            store.feed[0].caption = "A few rounds before work."
        case "recipe-photo", "recipe-open":
            store.feed[1].imageURL = RemoteImageCache.shared.socialPreviewPhoto("SunriseFoodPhoto")
            store.feed[1].caption = "My go-to lunch after a lift."
            store.feed[1].meal = PostMealSnapshot(
                name: "Lemon chicken bowl", date: lunch.date, totalCalories: 540,
                totalProteinGrams: 46, totalCarbohydrateGrams: 53, totalFatGrams: 16,
                entries: [
                    PostFoodLine(id: 1, name: "Grilled chicken", servings: 1, totalCalories: 220),
                    PostFoodLine(id: 2, name: "rice", servings: 1, totalCalories: 200),
                    PostFoodLine(id: 3, name: "cucumber", servings: 1, totalCalories: 20),
                    PostFoodLine(id: 4, name: "lemon dressing", servings: 1, totalCalories: 100)
                ],
                cookingInstructions: "Slice the chicken over warm rice. Add chopped cucumber and finish with lemon dressing."
            )
            store.feed.swapAt(0, 1)
        case "recipe":
            store.feed.swapAt(0, 1)
        default:
            break
        }
        store.forYou = store.feed
        store.comments = [
            1: [
                PostComment(
                    id: 10, postID: 1, author: mara, parentID: nil,
                    body: "That volume is up a long way on last week.",
                    replies: [
                        PostComment(
                            id: 11, postID: 1, author: aaron, parentID: 10,
                            body: "Third week of the block — it should be.",
                            replies: [], viewerIsAuthor: true,
                            createdAt: Date().addingTimeInterval(-60 * 40)
                        )
                    ],
                    viewerIsAuthor: false,
                    createdAt: Date().addingTimeInterval(-60 * 90)
                ),
                PostComment(
                    id: 12, postID: 1, author: mara, parentID: nil,
                    body: "What are you finishing on?",
                    replies: [], viewerIsAuthor: false,
                    createdAt: Date().addingTimeInterval(-60 * 20)
                ),
            ]
        ]
        return store
    }
}
#endif
