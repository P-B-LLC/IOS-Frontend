//
//  SocialAPIRepository.swift
//  IOS Frontend
//
//  OAS-generated feed, posting and following operations.
//

import Foundation
import RepbaseAPI

/// One page of the feed, and where the next one starts.
nonisolated struct FeedPage: Equatable, Sendable {
    var posts: [FeedPost]
    /// The opaque cursor for the following page. Nil at the end of the feed.
    var nextCursor: String?
}

actor SocialAPIRepository {
    private let configuration: APIConfiguration
    private let client: Client

    init(configuration: APIConfiguration, token: String) throws {
        self.configuration = configuration
        client = try RepbaseAPIClientFactory.makeAuthenticated(
            serverURL: configuration.serverURL,
            token: token,
            allowInsecureLocalhost: configuration.allowsInsecureLocalhost
        )
    }

    // MARK: - Reading

    func cookbook(postID: Int) async throws -> PublishedCookbook {
        switch try await client.socialPostsCookbookRetrieve(path: .init(id: postID)) {
        case .ok(let response):
            let body = try response.body.json
            return PublishedCookbook(name: body.name, recipes: body.recipes.map { recipe in
                SavedFoodMeal(name: recipe.name, ingredients: recipe.ingredients.map { item in
                    FoodSnapshotPolicy.attaching(to: FoodEntry(name: item.name, servings: FoodDecimal.value(item.servings),
                              nutritionPerServing: NutritionAmount(calories: FoodDecimal.value(item.calories),
                                proteinGrams: FoodDecimal.value(item.proteinGrams),
                                carbohydrateGrams: FoodDecimal.value(item.carbohydrateGrams),
                                fatGrams: FoodDecimal.value(item.fatGrams))),
                        sourceID: item.sourceId, servingDescription: item.servingDescription,
                        referenceQuantity: item.referenceQuantity, referenceUnit: item.referenceUnit,
                        nutrients: item.nutrients?.additionalProperties)
                }, cookingInstructions: recipe.cookingInstructions)
            })
        case .undocumented(let statusCode, _): throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    func saveCookbook(postID: Int) async throws -> Cookbook {
        let value: Components.Schemas.Cookbook
        switch try await client.socialPostsSaveCookbookCreate(path: .init(id: postID)) {
        case .created(let response): value = try response.body.json
        case .ok(let response): value = try response.body.json
        case .undocumented(let statusCode, let payload):
            throw await RepbaseAPIHTTPError.decode(statusCode: statusCode, payload: payload, unlabeled: ["cookbook"])
        }
        return Cookbook(id: value.id, name: value.name, recipeCount: value.recipeCount, capacity: value.capacity)
    }

    /// A page of what the people you follow have posted, newest first.
    ///
    /// Paged by cursor rather than by number because the feed is written to
    /// while it is read: someone posts, everything slides down one, and a
    /// numbered page two would repeat a post page one already showed.
    ///
    /// With `summaries`, workouts and recipes arrive with their totals and
    /// without their rows; `post(withID:)` has the rows when one is opened.
    func feed(after cursor: String? = nil, summaries: Bool = false) async throws -> FeedPage {
        let output = try await client.socialFeedList(
            query: .init(attachments: summaries ? .summary : nil, cursor: cursor)
        )
        switch output {
        case .ok(let response):
            let body = try response.body.json
            return FeedPage(
                posts: body.results.map(Self.post(from:)),
                nextCursor: try nextCursor(body.next)
            )
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    // MARK: - For You

    /// A page of For You: posts the server picked for this reader, best
    /// first, each saying why.
    ///
    /// Without a cursor the server ranks afresh, so the first page always
    /// reflects what the reader just did. Each later page is ranked from what
    /// the first left, re-scored for whatever the reader liked, dismissed or
    /// scrolled past since -- and never repeats a post an earlier page served.
    func forYou(after cursor: String? = nil, summaries: Bool = false) async throws -> FeedPage {
        let output = try await client.socialForYouList(
            query: .init(attachments: summaries ? .summary : nil, cursor: cursor)
        )
        switch output {
        case .ok(let response):
            let body = try response.body.json
            return FeedPage(
                posts: body.results.map(Self.post(from:)),
                nextCursor: try nextCursor(body.next)
            )
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    // Opt in only after regenerating RepbaseAPI from the matching schema.
    // An older server may lack Discover. Only a first-page 404 may fall back.
    func discover(after cursor: String? = nil) async throws -> FeedPage {
#if RYTIVO_DISCOVERY_API
        guard SocialFeedExperience.server().discoveryV2 == true else {
            guard cursor == nil else { throw APIServiceError.undocumentedStatus(404) }
            return FeedPage(posts: try await allPosts(fromFollowing: false), nextCursor: nil)
        }
        let output = try await client.socialDiscoverList(
            query: .init(attachments: SocialFeedExperience.isEnabled ? .summary : nil, cursor: cursor)
        )
        switch output {
        case .ok(let response):
            let body = try response.body.json
            return FeedPage(
                posts: body.results.map(Self.post(from:)),
                nextCursor: try nextCursor(body.next)
            )
        case .undocumented(let statusCode, _):
            if statusCode == 404 && cursor == nil {
                let posts = try await allPosts(fromFollowing: false)
                return FeedPage(posts: posts, nextCursor: nil)
            }
            throw APIServiceError.undocumentedStatus(statusCode)
        }
#else
        return FeedPage(posts: try await allPosts(fromFollowing: false), nextCursor: nil)
#endif
    }

    func savedMedia(after cursor: String?) async throws -> FeedPage {
#if RYTIVO_DISCOVERY_API
        switch try await client.socialBookmarksList(query: .init(cursor: cursor)) {
        case .ok(let response):
            let body = try response.body.json
            return FeedPage(posts: body.results.map(Self.post(from:)), nextCursor: try nextCursor(body.next))
        case .undocumented(let code, _):
            throw APIServiceError.undocumentedStatus(code)
        }
#else
        throw APIServiceError.undocumentedStatus(404)
#endif
    }

    func setBookmark(_ value: Bool, postID: Int) async throws {
#if RYTIVO_DISCOVERY_API
        if value {
            switch try await client.socialBookmarksPut(path: .init(id: postID)) {
            case .noContent: return
            case .undocumented(let code, _): throw APIServiceError.undocumentedStatus(code)
            }
        }
        switch try await client.socialBookmarksDestroy(path: .init(id: postID)) {
        case .noContent: return
        case .undocumented(let code, _): throw APIServiceError.undocumentedStatus(code)
        }
#else
        throw APIServiceError.undocumentedStatus(404)
#endif
    }

    /// What was on screen in For You, and for how long. At most fifty per
    /// call -- the tracker batches them -- and posts the reader can no longer
    /// see are ignored by the server rather than refused, so a batch never
    /// fails because something in it was deleted meanwhile.
    func recordAttention(_ batch: AttentionBatch, measured: Bool = true) async throws {
        guard !batch.summaries.isEmpty else { return }
        let body: Components.Schemas.ImpressionBatchRequest
        if measured {
            body = Self.summaries(batch)
        } else {
            // Version 1: what was on screen and for how long, and how far a
            // clip got. No batch id, as it never had one.
            body = Components.Schemas.ImpressionBatchRequest(
                events: batch.summaries.map { summary in
                    Components.Schemas.ImpressionRequest(
                        post: summary.postID,
                        dwellMs: summary.dwellMilliseconds,
                        watchMs: summary.coverageMilliseconds,
                        completed: summary.completed,
                        surface: Self.surface(summary.surface)
                    )
                }
            )
        }
        let output = try await client.socialImpressionsCreate(body: .json(body))
        switch output {
        case .accepted:
            return
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    private static func summaries(_ batch: AttentionBatch) -> Components.Schemas.ImpressionBatchRequest {
        Components.Schemas.ImpressionBatchRequest(
                events: batch.summaries.map { summary in
                    Components.Schemas.ImpressionRequest(
                        post: summary.postID,
                        dwellMs: summary.dwellMilliseconds,
                        completed: summary.completed,
                        surface: Self.surface(summary.surface),
                        sequence: summary.sequence,
                        observedAt: summary.observedAt,
                        activeDwellMs: summary.activeDwellMilliseconds,
                        playbackMs: summary.playbackMilliseconds,
                        coverageMs: summary.coverageMilliseconds,
                        // Native loops and user replays share the same raw
                        // counter. Omit ambiguous repeat evidence on the wire.
                        rewatchMs: nil,
                        playbackFailed: summary.playbackFailed,
                        attachmentOpened: summary.attachmentOpened,
                        attachmentReadMs: summary.attachmentReadMilliseconds
                    )
                },
                schemaVersion: 2,
                batchId: batch.id.uuidString.lowercased(),
                sessionId: batch.sessionID.uuidString.lowercased()
        )
    }

    private static func surface(_ name: String) -> Components.Schemas.ImpressionRequest.SurfacePayload {
        switch name {
        case "following": .init(value1: .following)
        case "discover": .init(value1: .discover)
        case "profile": .init(value1: .profile)
        case "for_you": .init(value1: .forYou)
        default: .init(value1: .other)
        }
    }

    /// "More like this", and taking it back. Both are idempotent, and saying
    /// it replaces any other choice on the same post.
    func setMoreLikeThis(_ more: Bool, postID: Int) async throws {
        if more {
            switch try await client.socialPostsMoreLikeThisCreate(path: .init(id: postID)) {
            case .noContent:
                return
            case .undocumented(let statusCode, _):
                throw APIServiceError.undocumentedStatus(statusCode)
            }
        }
        switch try await client.socialPostsMoreLikeThisDestroy(path: .init(id: postID)) {
        case .noContent:
            return
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    /// "Fewer like this", and taking it back. Both are idempotent, and saying
    /// it replaces any other choice on the same post.
    func setFewerLikeThis(_ fewer: Bool, postID: Int) async throws {
        if fewer {
            switch try await client.socialPostsFewerLikeThisCreate(path: .init(id: postID)) {
            case .noContent:
                return
            case .undocumented(let statusCode, _):
                throw APIServiceError.undocumentedStatus(statusCode)
            }
        }
        switch try await client.socialPostsFewerLikeThisDestroy(path: .init(id: postID)) {
        case .noContent:
            return
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    /// "Not interested", and taking it back. Both are idempotent.
    func setNotInterested(_ notInterested: Bool, postID: Int) async throws {
        if notInterested {
            switch try await client.socialPostsNotInterestedCreate(path: .init(id: postID)) {
            case .noContent:
                return
            case .undocumented(let statusCode, _):
                throw APIServiceError.undocumentedStatus(statusCode)
            }
        }
        switch try await client.socialPostsNotInterestedDestroy(path: .init(id: postID)) {
        case .noContent:
            return
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    /// What For You has picked up about the reader, the topics they hid, and
    /// whether it is personalised at all.
    /// Which parts of the new Social the server has given this account. A
    /// part the server leaves out is off.
    func features() async throws -> SocialFeatures {
        switch try await client.socialFeaturesRetrieve() {
        case .ok(let response):
            let payload = try response.body.json
            var flags = SocialFeatures(
                newFeed: payload.newFeed ?? false,
                autoplay: payload.autoplay ?? false,
                measurement: payload.measurementV2 ?? false,
                sounds: payload.sounds ?? false,
                takes: payload.takes ?? false
            )
#if RYTIVO_DISCOVERY_API
            flags.discoveryV2 = payload.discoveryV2
            flags.privateBookmarks = payload.privateBookmarks
#endif
            return flags
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    func forYouPreferences() async throws -> ForYouPreferences {
        switch try await client.socialForYouPreferencesRetrieve() {
        case .ok(let response):
            return Self.preferences(from: try response.body.json)
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    /// Changes any of the choices. Nil leaves one as it is. A topic cannot
    /// be both hidden and added. Answers with the preferences as they now
    /// stand, interests included.
    func updateForYouPreferences(
        personalized: Bool? = nil,
        hiddenTopics: [String]? = nil,
        addedTopics: [String]? = nil
    ) async throws -> ForYouPreferences {
        let output = try await client.socialForYouPreferencesPartialUpdate(
            body: .json(Components.Schemas.PatchedUpdateForYouPreferencesRequest(
                personalized: personalized,
                hiddenTopics: hiddenTopics,
                addedTopics: addedTopics
            ))
        )
        switch output {
        case .ok(let response):
            return Self.preferences(from: try response.body.json)
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    /// Starts For You fresh: what the reader did before now stops counting,
    /// and their viewing history is deleted on the server.
    func startForYouFresh() async throws -> ForYouPreferences {
        switch try await client.socialForYouHistoryDestroy() {
        case .ok(let response):
            return Self.preferences(from: try response.body.json)
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    /// People worth following, each with why.
    func suggestedPeople(limit: Int = 10) async throws -> [SuggestedPerson] {
        switch try await client.socialSuggestedPeopleList(query: .init(limit: limit)) {
        case .ok(let response):
            return try response.body.json.map(Self.suggested(from:))
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    /// "Not this person", for six months, and taking it back.
    func setSuggestionDismissed(_ dismissed: Bool, userID: Int) async throws {
        if dismissed {
            switch try await client.socialSuggestedPeopleDismissCreate(path: .init(id: userID)) {
            case .noContent:
                return
            case .undocumented(let statusCode, _):
                throw APIServiceError.undocumentedStatus(statusCode)
            }
        }
        switch try await client.socialSuggestedPeopleDismissDestroy(path: .init(id: userID)) {
        case .noContent:
            return
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    /// One person's posts, already narrowed by the server to what the reader
    /// is allowed to see.
    /// Everyone's posts, newest first — what Discover shows.
    ///
    /// The unfiltered post list, not the feed. The feed is deliberately only
    /// the people you follow; this is the same visibility rules applied to
    /// everybody, so a stranger's public post is here and their private one
    /// is not.
    /// - Parameter fromFollowing: `false` for the people the reader does not
    ///   follow, which is what Discover is; `true` for the ones they do; nil
    ///   for everybody. The split is the server's rather than a filter over a
    ///   page it happened to send, because this list is capped — filtering
    ///   five pages down to the strangers in them would leave a Discover tab
    ///   whose length depended on how much of the page was people you already
    ///   follow.
    func allPosts(
        matching search: String? = nil,
        fromFollowing: Bool? = nil,
        limitPages: Int = 5
    ) async throws -> [FeedPost] {
        let term = Self.searchTerm(search)
        var page: Int?
        var visited: Set<Int> = []
        var values: [FeedPost] = []
        var pagesRead = 0
        repeat {
            let output = try await client.socialPostsList(
                query: .init(fromFollowing: fromFollowing, page: page, search: term)
            )
            let body: Components.Schemas.PaginatedPostList
            switch output {
            case .ok(let response):
                body = try response.body.json
            case .undocumented(let statusCode, _):
                throw APIServiceError.undocumentedStatus(statusCode)
            }
            values.append(contentsOf: body.results.map(Self.post(from:)))
            pagesRead += 1
            // Capped. Every post on the server is not a thing to pull down in
            // one go, and nobody scrolls past the first few hundred.
            page = pagesRead < limitPages
                ? try nextPage(body.next, visited: &visited)
                : nil
        } while page != nil
        return values
    }

    func posts(byAuthor authorID: Int) async throws -> [FeedPost] {
        var page: Int?
        var visited: Set<Int> = []
        var values: [FeedPost] = []
        // Paged through rather than stopping at the first page: a profile is
        // the one place somebody scrolls back through everything they have
        // posted, and a count that stops at twenty would be wrong.
        repeat {
            let output = try await client.socialPostsList(
                query: .init(author: authorID, page: page)
            )
            let body: Components.Schemas.PaginatedPostList
            switch output {
            case .ok(let response):
                body = try response.body.json
            case .undocumented(let statusCode, _):
                throw APIServiceError.undocumentedStatus(statusCode)
            }
            values.append(contentsOf: body.results.map(Self.post(from:)))
            page = try nextPage(body.next, visited: &visited)
        } while page != nil
        return values
    }

    // MARK: - Posting

    /// Posts something the signed-in user owns, or a photo or video alone.
    ///
    /// Only which object, never its contents: the server reads the workout,
    /// meal or entry itself and builds the snapshot from it, so nothing the
    /// phone sends can decide what a post claims was done. A `.media` post
    /// names no source; its picture is the post.
    @discardableResult
    func post(
        kind: PostKind,
        sourceID: Int?,
        caption: String,
        visibility: PostVisibility,
        showsWeights: Bool = true,
        photo: PostPhoto? = nil,
        // How the meal was made. The server keeps it on a meal post's
        // snapshot and ignores it for any other kind.
        cookingInstructions: String = "",
        // A clip goes up next, to the post this makes. Says so, because a
        // media post with no photo is otherwise refused as empty -- and it
        // stays its author's alone until the clip is ready.
        expectsVideo: Bool = false,
        // The post this is a take of. The server decides whether it may be.
        takeOf sourcePostID: Int? = nil
    ) async throws -> FeedPost {
        guard let kindPayload = Components.Schemas.CreatePostKindEnum(
            rawValue: kind.apiValue
        ), let visibilityPayload = Components.Schemas.VisibilityEnum(
            rawValue: visibility.rawValue
        ) else {
            throw APIServiceError.malformedResponse
        }

        // A type the contract does not list is refused here rather than sent
        // and refused there, since the 400 would name a field the user never
        // saw. Nil for both halves means no photo, which is the normal case.
        var contentType: Components.Schemas.ContentTypeEnum?
        if let photo {
            guard let accepted = Components.Schemas.ContentTypeEnum(
                rawValue: photo.contentType
            ) else {
                throw APIServiceError.malformedResponse
            }
            contentType = accepted
        }

        try await AccountSafetyConsent.require(client: client)
        let output = try await client.socialPostsCreate(
            body: .json(
                Components.Schemas.CreatePostRequest(
                    kind: kindPayload,
                    sourceId: sourceID,
                    caption: caption,
                    showsWeights: showsWeights,
                    visibility: .init(value1: visibilityPayload),
                    contentType: contentType,
                    imageBase64: photo?.base64,
                    // Omitted rather than sent blank, so an empty box does
                    // not read as somebody having written nothing on purpose.
                    cookingInstructions: cookingInstructions.isEmpty
                        ? nil
                        : cookingInstructions,
                    expectsVideo: expectsVideo ? true : nil,
                    sourcePostId: sourcePostID.map(Int64.init)
                )
            )
        )
        switch output {
        case .created(let response):
            return Self.post(from: try response.body.json)
        case .undocumented(let statusCode, let payload):
            // The server's own sentence: "Add a photo or a video to post." is
            // something to act on, and "HTTP 400" is not.
            throw await RepbaseAPIHTTPError.decode(
                statusCode: statusCode, payload: payload, unlabeled: Self.postRefusalFields
            )
        }
    }

    /// Fields whose refusals are already sentences about the post being made.
    private static let postRefusalFields: Set<String> = [
        "image_base64", "source_id", "video", "caption", "kind", "source_post_id",
    ]

    /// The caption and who can see it. The snapshot is a record of what
    /// happened and the API will not take an edit to it.
    @discardableResult
    func update(
        _ postID: Int,
        caption: String,
        visibility: PostVisibility
    ) async throws -> FeedPost {
        guard let visibilityPayload = Components.Schemas.VisibilityEnum(
            rawValue: visibility.rawValue
        ) else {
            throw APIServiceError.malformedResponse
        }

        try await AccountSafetyConsent.require(client: client)
        let output = try await client.socialPostsPartialUpdate(
            path: .init(id: postID),
            body: .json(
                // Unwrapped, unlike the create request: an optional field is
                // generated as the enum itself rather than behind a payload.
                Components.Schemas.PatchedUpdatePostRequest(
                    caption: caption,
                    visibility: visibilityPayload
                )
            )
        )
        switch output {
        case .ok(let response):
            return Self.post(from: try response.body.json)
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    func delete(_ postID: Int) async throws {
        let output = try await client.socialPostsDestroy(path: .init(id: postID))
        switch output {
        case .noContent:
            return
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    // MARK: - Liking, reposting, commenting

    /// Sets whether the reader likes this post, and answers with the card as
    /// it now stands.
    ///
    /// The server sends the whole post back rather than a count, so the reply
    /// also carries any likes and comments that arrived while this one was in
    /// flight. Both directions are idempotent: a second tap, or a retry of a
    /// request whose answer was lost, lands on the same state.
    func setLiked(_ liked: Bool, postID: Int) async throws -> FeedPost {
        if liked {
            switch try await client.socialPostsLikeCreate(path: .init(id: postID)) {
            case .ok(let response):
                return Self.post(from: try response.body.json)
            case .undocumented(let statusCode, _):
                throw APIServiceError.undocumentedStatus(statusCode)
            }
        }
        switch try await client.socialPostsLikeDestroy(path: .init(id: postID)) {
        case .ok(let response):
            return Self.post(from: try response.body.json)
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    /// Says "I tried this" about a post, or takes it back, and answers with
    /// the card as it now stands. Idempotent in both directions.
    func setTried(_ tried: Bool, postID: Int) async throws -> FeedPost {
        if tried {
            switch try await client.socialPostsTriedCreate(path: .init(id: postID)) {
            case .ok(let response):
                return Self.post(from: try response.body.json)
            case .undocumented(let statusCode, _):
                throw APIServiceError.undocumentedStatus(statusCode)
            }
        }
        switch try await client.socialPostsTriedDestroy(path: .init(id: postID)) {
        case .ok(let response):
            return Self.post(from: try response.body.json)
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    /// Passes the post on to the reader's followers, or takes it back.
    ///
    /// Answers with the **original**, which is not always the post asked
    /// about: reposting a repost passes on what it points at, and the counts
    /// that changed are the original's.
    func setReposted(_ reposted: Bool, postID: Int) async throws -> FeedPost {
        if reposted {
            switch try await client.socialPostsRepostCreate(path: .init(id: postID)) {
            case .ok(let response):
                return Self.post(from: try response.body.json)
            case .undocumented(let statusCode, _):
                throw APIServiceError.undocumentedStatus(statusCode)
            }
        }
        switch try await client.socialPostsRepostDestroy(path: .init(id: postID)) {
        case .ok(let response):
            return Self.post(from: try response.body.json)
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    /// Copies a posted workout into the reader's own workouts.
    ///
    /// Exercises and their set counts, not weights: what is saved is a plan to
    /// follow, not a record of somebody else's session. The name comes back
    /// because it is not always the one on the post — a copy of a workout you
    /// already have is named after who it came from.
    func saveWorkout(fromPost postID: Int) async throws -> SavedWorkoutOutcome {
        let output = try await client.socialPostsSaveWorkoutCreate(
            path: .init(id: postID)
        )
        switch output {
        case .created(let response):
            let result = try response.body.json
            return SavedWorkoutOutcome(
                workoutID: result.workout,
                name: result.name,
                exerciseCount: result.exerciseCount,
                wasRenamed: result.renamed
            )
        // 200 rather than 201: this post had been saved before and the
        // server handed back the copy instead of making a second one.
        case .ok(let response):
            let result = try response.body.json
            return SavedWorkoutOutcome(
                workoutID: result.workout,
                name: result.name,
                exerciseCount: result.exerciseCount,
                wasRenamed: result.renamed,
                wasAlreadySaved: true
            )
        case .undocumented(let statusCode, let payload):
            throw await RepbaseAPIHTTPError.decode(statusCode: statusCode, payload: payload, unlabeled: ["post"])
        }
    }

    /// Copies a posted meal into the reader's own saved meals.
    ///
    /// Returns the name for the same reason the workout call does: saved meal
    /// names are unique per person and everyone has a "Meal 1", so the copy
    /// very often lands under a different one.
    func saveMeal(fromPost postID: Int, cookbookID: Int) async throws -> SavedMealOutcome {
        let output = try await client.socialPostsSaveMealCreate(
            path: .init(id: postID),
            body: .json(.init(cookbook: Int64(cookbookID)))
        )
        switch output {
        case .created(let response):
            let result = try response.body.json
            return SavedMealOutcome(
                mealID: result.meal,
                name: result.name,
                itemCount: result.itemCount,
                wasRenamed: result.renamed
            )
        // See saveWorkout: 200 means it was already there.
        case .ok(let response):
            let result = try response.body.json
            return SavedMealOutcome(
                mealID: result.meal,
                name: result.name,
                itemCount: result.itemCount,
                wasRenamed: result.renamed,
                wasAlreadySaved: true
            )
        case .undocumented(let statusCode, let payload):
            throw await RepbaseAPIHTTPError.decode(statusCode: statusCode, payload: payload, unlabeled: ["cookbook", "post"])
        }
    }

    /// Reports a post.
    ///
    /// Returns whether this reader had already reported it. The server answers
    /// 200 rather than an error in that case, so both outcomes are successes
    /// and the difference is only what the app says afterwards.
    func report(
        postID: Int,
        reason: PostReportReason,
        detail: String
    ) async throws -> Bool {
        let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        let output = try await client.socialPostsReportCreate(
            path: .init(id: postID),
            body: .json(
                Components.Schemas.ReportPostRequest(
                    reason: Components.Schemas.ReasonEnum(rawValue: reason.rawValue)
                        ?? .other,
                    detail: trimmed.isEmpty ? nil : trimmed
                )
            )
        )
        switch output {
        case .created:
            return false
        case .ok:
            return true
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    /// Blocks somebody. The server drops any following in either direction.
    func reportComment(commentID: Int, reason: PostReportReason, detail: String) async throws {
        let output = try await client.socialCommentsReportCreate(
            path: .init(id: commentID),
            body: .json(Components.Schemas.ReportPostRequest(
                reason: Components.Schemas.ReasonEnum(rawValue: reason.rawValue) ?? .other,
                detail: detail.trimmingCharacters(in: .whitespacesAndNewlines))))
        switch output {
        case .created, .ok: return
        case .undocumented(let status, _): throw APIServiceError.undocumentedStatus(status)
        }
    }

    func block(userID: Int) async throws {
        let output = try await client.socialBlocksCreate(
            body: .json(Components.Schemas.BlockRequest(blocked: userID))
        )
        switch output {
        case .created:
            return
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    /// Everyone this reader has blocked, so a block can be lifted again.
    func blocks() async throws -> [BlockedPerson] {
        var page: Int?
        var visited: Set<Int> = []
        var values: [BlockedPerson] = []
        repeat {
            let output = try await client.socialBlocksList(query: .init(page: page))
            let response: Components.Schemas.PaginatedBlockList
            switch output {
            case .ok(let success):
                response = try success.body.json
            case .undocumented(let statusCode, _):
                throw APIServiceError.undocumentedStatus(statusCode)
            }
            values.append(contentsOf: response.results.map(Self.blocked(from:)))
            page = try nextPage(response.next, visited: &visited)
        } while page != nil
        return values
    }

    /// Lifts a block, by the id of the block itself rather than the person.
    func unblock(blockID: Int) async throws {
        let output = try await client.socialBlocksDestroy(path: .init(id: blockID))
        switch output {
        case .noContent:
            return
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    private static func blocked(
        from payload: Components.Schemas.Block
    ) -> BlockedPerson {
        BlockedPerson(
            id: payload.id,
            person: author(from: payload.blockedUser.value1)
        )
    }

    /// One post, for a page opened from somewhere the feed does not cover.
    func post(withID id: Int) async throws -> FeedPost {
        switch try await client.socialPostsRetrieve(path: .init(id: id)) {
        case .ok(let response):
            return Self.post(from: try response.body.json)
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    /// Every thread on a post, oldest first, replies nested inside each.
    func uploadVideo(postID: Int, draft: PostVideoDraft) async throws -> FeedPost {
        try await draft.validate()
        try await AccountSafetyConsent.require(client: client)
        let bytes = VideoUploadBody.file(draft.fileURL, size: draft.sizeBytes)
        let body: Operations.SocialPostsVideoCreate.Input.Body = draft.contentType == "video/quicktime"
            ? .videoQuicktime(bytes) : .videoMp4(bytes)
        switch try await client.socialPostsVideoCreate(path: .init(id: postID), body: body) {
        case .ok(let response): return Self.post(from: try response.body.json)
        case .undocumented(let statusCode, let payload):
            // "Finish your pending video before uploading another." says what
            // to do; the status code alone does not.
            throw await RepbaseAPIHTTPError.decode(
                statusCode: statusCode, payload: payload, unlabeled: Self.postRefusalFields
            )
        }
    }

    /// A lost upload reply must not create another post or replace a running job.
    func recordVideoPlayback(postID: Int, failed: Bool) async {
        // Best effort: telemetry must not make playback fail, and contains no media URL.
        _ = try? await client.videoEventsCreate(body: .json(.init(postId: postID,
            event: failed ? .playbackError : .playbackStarted)))
    }

    func retryVideo(postID: Int, draft: PostVideoDraft) async throws -> FeedPost {
        let current = try await post(withID: postID)
        if let video = current.video {
            if !video.failed { return current }
            switch try await client.socialPostsVideoDestroy(path: .init(id: postID)) {
            case .ok: break
            case .undocumented(let statusCode, _): throw APIServiceError.undocumentedStatus(statusCode)
            }
        }
        return try await uploadVideo(postID: postID, draft: draft)
    }

    func comments(forPost postID: Int) async throws -> [PostComment] {
        var page: Int?
        var visited: Set<Int> = []
        var values: [PostComment] = []
        repeat {
            let output = try await client.socialCommentsList(
                query: .init(page: page, post: postID)
            )
            let response: Components.Schemas.PaginatedPostCommentList
            switch output {
            case .ok(let success):
                response = try success.body.json
            case .undocumented(let statusCode, _):
                throw APIServiceError.undocumentedStatus(statusCode)
            }
            values.append(contentsOf: response.results.map(Self.comment(from:)))
            page = try nextPage(response.next, visited: &visited)
        } while page != nil
        return values
    }

    @discardableResult
    func addComment(
        _ body: String,
        toPost postID: Int,
        replyingTo parentID: Int?
    ) async throws -> PostComment {
        try await AccountSafetyConsent.require(client: client)
        let output = try await client.socialCommentsCreate(
            body: .json(
                Components.Schemas.PostCommentRequest(
                    post: postID,
                    parent: parentID,
                    body: body
                )
            )
        )
        switch output {
        case .created(let response):
            return Self.comment(from: try response.body.json)
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    func deleteComment(_ commentID: Int) async throws {
        let output = try await client.socialCommentsDestroy(path: .init(id: commentID))
        switch output {
        case .noContent:
            return
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    // MARK: - Following

    /// Everybody, or the people matching a search.
    ///
    /// The search is the server's rather than a filter over what was already
    /// downloaded. The people worth finding are mostly the ones not on screen
    /// yet — somebody who has never posted appears in no feed at all — and a
    /// client-side filter can only ever narrow what it already holds.
    func people(matching search: String? = nil) async throws -> [PostAuthor] {
        let term = Self.searchTerm(search)
        return try await pagedPeople { page in
            switch try await self.client.usersList(
                query: .init(page: page, search: term)
            ) {
            case .ok(let response): return try response.body.json
            case .undocumented(let statusCode, _):
                throw APIServiceError.undocumentedStatus(statusCode)
            }
        }
    }

    /// A term worth sending, or nil for no search at all.
    ///
    /// Whitespace alone is not a search. Sent as an empty string the
    /// parameter would be present and blank, which this server happens to
    /// read as no filter — but relying on that makes an empty box depend on
    /// a server-side detail, and the day it changes the page silently empties.
    private static func searchTerm(_ raw: String?) -> String? {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    func followers(of userID: Int) async throws -> [PostAuthor] {
        try await pagedPeople { page in
            switch try await self.client.usersFollowersList(
                path: .init(id: userID),
                query: .init(page: page)
            ) {
            case .ok(let response): return try response.body.json
            case .undocumented(let statusCode, _):
                throw APIServiceError.undocumentedStatus(statusCode)
            }
        }
    }

    func following(of userID: Int) async throws -> [PostAuthor] {
        try await pagedPeople { page in
            switch try await self.client.usersFollowingList(
                path: .init(id: userID),
                query: .init(page: page)
            ) {
            case .ok(let response): return try response.body.json
            case .undocumented(let statusCode, _):
                throw APIServiceError.undocumentedStatus(statusCode)
            }
        }
    }

    private func pagedPeople(
        request: (Int?) async throws -> Components.Schemas.PaginatedPublicRepbaseUserList
    ) async throws -> [PostAuthor] {
        var page: Int?
        var visited: Set<Int> = []
        var values: [PostAuthor] = []
        repeat {
            let body = try await request(page)
            values.append(contentsOf: body.results.map(Self.author(from:)))
            page = try nextPage(body.next, visited: &visited)
        } while page != nil
        return values
    }

    /// What happened when the button was pressed.
    ///
    /// A closed profile cannot be followed outright, so the same tap means
    /// two different things and the button has to know which.
    enum FollowOutcome {
        case following
        case requested
    }

    @discardableResult
    func follow(_ userID: Int) async throws -> FollowOutcome {
        let output = try await client.usersFollowCreate(path: .init(id: userID))
        switch output {
        case .created, .ok:
            return .following
        case .accepted:
            return .requested
        case .conflict:
            // A block stands between the two people. Reported rather than
            // retried: nothing the app does will make this succeed.
            throw APIServiceError.undocumentedStatus(409)
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    func unfollow(_ userID: Int) async throws {
        let output = try await client.usersFollowDestroy(path: .init(id: userID))
        switch output {
        case .noContent:
            return
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    // MARK: - Requests waiting on you

    func followRequests() async throws -> [FollowRequestSummary] {
        let output = try await client.socialFollowRequestsList(query: .init())
        switch output {
        case .ok(let response):
            return try response.body.json.results.map {
                FollowRequestSummary(
                    id: $0.id,
                    requesterID: $0.requesterId,
                    username: $0.username,
                    firstName: $0.firstName,
                    lastName: $0.lastName,
                    photoURL: $0.profilePhotoUrl
                )
            }
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    // MARK: - What has happened to you

    func notifications() async throws -> [SocialNotification] {
        var page: Int?
        var visited: Set<Int> = [1]
        var rowsByID: [Int: SocialNotification] = [:]
        // A group can span API pages. Read the complete notification history,
        // not just page one, before claiming totals for each post. Requests
        // remain sequential/cancellable and never fetch a full post per row.
        repeat {
            try Task.checkCancellation()
            let output = try await client.socialNotificationsList(query: .init(page: page))
            let body: Components.Schemas.PaginatedNotificationList
            switch output {
            case .ok(let response):
                body = try response.body.json
            case .undocumented(let statusCode, _):
                throw APIServiceError.undocumentedStatus(statusCode)
            }
            try Task.checkCancellation()
            for value in body.results {
                var row = NotificationPayloadMapping.notification(from: value)
                row.isRead = row.isRead || (rowsByID[row.id]?.isRead ?? false)
                rowsByID[row.id] = row
            }
            page = try nextPage(body.next, visited: &visited)
        } while page != nil
        return rowsByID.values.sorted(by: SocialNotificationGrouping.newestFirst)
    }

    @discardableResult
    func unreadNotificationCount() async throws -> Int {
        let output = try await client.socialNotificationsUnreadCountRetrieve()
        switch output {
        case .ok(let response):
            return try response.body.json.unread
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    func markNotificationsRead(ids: [Int]) async throws -> Int {
        // No empty/omitted request: the legacy no-body meaning is mark-all.
        guard !ids.isEmpty, ids.count <= 500, ids.allSatisfy({ $0 > 0 }) else {
            throw APIServiceError.malformedResponse
        }
        let output = try await client.socialNotificationsReadCreate(
            body: .json(Components.Schemas.NotificationReadRequest(ids: ids))
        )
        switch output {
        case .ok(let response):
            return try response.body.json.unread
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    func approveFollowRequest(_ id: Int) async throws {
        let output = try await client.socialFollowRequestsApproveCreate(
            path: .init(id: id)
        )
        switch output {
        case .noContent:
            return
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    func declineFollowRequest(_ id: Int) async throws {
        let output = try await client.socialFollowRequestsDestroy(
            path: .init(id: id)
        )
        switch output {
        case .noContent:
            return
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    // MARK: - Mapping

    private static func video(from payload: Components.Schemas.PostVideo) -> PostVideoMedia {
        PostVideoMedia(url: payload.url.flatMap { URL(string: $0) },
                       thumbnailURL: payload.thumbnailUrl.flatMap { URL(string: $0) },
                       status: payload.status, processingState: payload.processingState,
                       width: payload.width, height: payload.height,
                       durationMilliseconds: payload.durationMs)
    }

    private static func post(from payload: Components.Schemas.Post) -> FeedPost {
        var value = FeedPost(
            id: payload.id,
            author: author(from: payload.author.value1),
            kind: PostKind(payload.kind),
            caption: payload.caption,
            // A URL the server built. Dropped rather than guessed at if it is
            // not one, so a card draws without its photo instead of failing.
            imageURL: payload.imageUrl.flatMap { URL(string: $0) },
            // Falls back to the original here as well as on the server. The
            // server already answers with it when no smaller copy exists, so
            // this covers only the case of a build talking to an older one.
            feedImageURL: payload.feedImageUrl.flatMap { URL(string: $0) }
                ?? payload.imageUrl.flatMap { URL(string: $0) },
            // An unknown visibility reads as the most private thing it could
            // be, so a build that has not learned a new level never draws
            // something as more widely shared than it is.
            visibility: PostVisibility(rawValue: payload.visibility) ?? .privateToMe,
            createdAt: payload.createdAt,
            viewerFollowsAuthor: payload.viewerFollowsAuthor,
            sourceID: payload.sourceId,
            workout: payload.workout.map { workout(from: $0.value1) },
            meal: payload.meal.map { meal(from: $0.value1) },
            planner: payload.planner.map { planner(from: $0.value1) },
            cookbook: payload.cookbook.map { CookbookPostSummary(name: $0.value1.name, recipeCount: $0.value1.recipeCount) },
            likeCount: payload.likeCount,
            commentCount: payload.commentCount,
            repostCount: payload.repostCount,
            viewerHasLiked: payload.viewerHasLiked,
            viewerHasReposted: payload.viewerHasReposted,
            viewerHasSaved: payload.viewerSaved,
            showsWeights: payload.showsWeights,
            viewerIsAuthor: payload.viewerIsAuthor,
            repostOf: payload.repostOf.map { reposted(from: $0.value1) },
            video: payload.video.map { video(from: $0.value1) },
            publishedAt: payload.publishedAt,
            moderationStatus: payload.moderationStatus,
            source: payload.isTake == true ? credit(payload.source?.value1) : nil,
            takeCount: payload.takeCount ?? 0,
            viewerCanTake: payload.viewerCanTake ?? false,
            triedCount: payload.triedCount ?? 0,
            viewerHasTried: payload.viewerHasTried ?? false,
            sound: (payload.sound?.value1).map(sound)
        )
#if RYTIVO_DISCOVERY_API
        value.viewerBookmarked = payload.viewerBookmarked == true
#endif
        return value
    }

    /// A For You post: the same card as any other, plus why it is there.
    ///
    /// The contract gives For You its own post type, field for field the
    /// same as `Post` with `recommendation` beside them, so it is mapped here
    /// rather than squeezed through the other.
    private static func post(from payload: Components.Schemas.ForYouPost) -> FeedPost {
        var value = FeedPost(
            id: payload.id,
            author: author(from: payload.author.value1),
            kind: PostKind(payload.kind),
            caption: payload.caption,
            imageURL: payload.imageUrl.flatMap { URL(string: $0) },
            feedImageURL: payload.feedImageUrl.flatMap { URL(string: $0) }
                ?? payload.imageUrl.flatMap { URL(string: $0) },
            visibility: PostVisibility(rawValue: payload.visibility) ?? .privateToMe,
            createdAt: payload.createdAt,
            viewerFollowsAuthor: payload.viewerFollowsAuthor,
            sourceID: payload.sourceId,
            workout: payload.workout.map { workout(from: $0.value1) },
            meal: payload.meal.map { meal(from: $0.value1) },
            planner: payload.planner.map { planner(from: $0.value1) },
            cookbook: payload.cookbook.map { CookbookPostSummary(name: $0.value1.name, recipeCount: $0.value1.recipeCount) },
            likeCount: payload.likeCount,
            commentCount: payload.commentCount,
            repostCount: payload.repostCount,
            viewerHasLiked: payload.viewerHasLiked,
            viewerHasReposted: payload.viewerHasReposted,
            viewerHasSaved: payload.viewerSaved,
            showsWeights: payload.showsWeights,
            viewerIsAuthor: payload.viewerIsAuthor,
            repostOf: payload.repostOf.map { reposted(from: $0.value1) },
            video: payload.video.map { video(from: $0.value1) },
            recommendation: PostRecommendation(
                reason: payload.recommendation.value1.reason,
                label: payload.recommendation.value1.label
            ),
            publishedAt: payload.publishedAt,
            moderationStatus: payload.moderationStatus,
            source: payload.isTake == true ? credit(payload.source?.value1) : nil,
            takeCount: payload.takeCount ?? 0,
            viewerCanTake: payload.viewerCanTake ?? false,
            triedCount: payload.triedCount ?? 0,
            viewerHasTried: payload.viewerHasTried ?? false,
            sound: (payload.sound?.value1).map(sound)
        )
#if RYTIVO_DISCOVERY_API
        value.viewerBookmarked = payload.viewerBookmarked == true
#endif
        return value
    }

    private static func preferences(
        from payload: Components.Schemas.ForYouPreferences
    ) -> ForYouPreferences {
        ForYouPreferences(
            personalized: payload.personalized,
            hiddenTopics: payload.hiddenTopics,
            historyClearedAt: payload.historyClearedAt,
            interests: payload.interests.map {
                ForYouInterest(
                    topic: $0.topic,
                    label: $0.label,
                    // Clamped, so a bar can never be drawn past its track.
                    strength: min(max($0.strength, 0), 1),
                    declared: $0.declared
                )
            },
            hideableTopics: payload.hideableTopics.map {
                ForYouTopic(topic: $0.topic, label: $0.label)
            },
            addedTopics: payload.addedTopics,
            addableTopics: payload.addableTopics.map {
                ForYouTopic(topic: $0.topic, label: $0.label)
            }
        )
    }

    private static func suggested(
        from payload: Components.Schemas.SuggestedPerson
    ) -> SuggestedPerson {
        SuggestedPerson(
            person: author(from: payload.person.value1),
            reason: payload.reason,
            label: payload.label
        )
    }

    private static func sound(_ payload: Components.Schemas.PostSound) -> PostSoundCredit {
        let owner = payload.owner.value1
        let name = "\(owner.firstName) \(owner.lastName)".trimmingCharacters(in: .whitespaces)
        return PostSoundCredit(id: payload.id, title: payload.title, ownerName: name.isEmpty ? owner.username : name)
    }

    /// The takes posted of a post that the reader may see, newest first, a
    /// page at a time. Summaries: this is a list of cards.
    func takes(ofPost postID: Int, after cursor: String? = nil) async throws -> FeedPage {
        let output = try await client.socialPostsTakesList(
            path: .init(id: postID), query: .init(attachments: .summary, cursor: cursor)
        )
        switch output {
        case .ok(let response):
            let body = try response.body.json
            return FeedPage(posts: body.results.map(Self.post(from:)), nextCursor: try nextCursor(body.next))
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    /// The credit on a take. A take whose source the reader may not see
    /// still has one, saying only that.
    private static func credit(_ payload: Components.Schemas.PostSource?) -> PostSourceCredit {
        guard let payload, payload.available, let author = payload.author?.value1 else {
            return PostSourceCredit()
        }
        let name = "\(author.firstName) \(author.lastName)".trimmingCharacters(in: .whitespaces)
        return PostSourceCredit(
            postID: payload.postId,
            authorName: name.isEmpty ? author.username : name,
            title: payload.title
        )
    }

    private static func reposted(
        from payload: Components.Schemas.RepostedPost
    ) -> RepostedPost {
        RepostedPost(
            id: payload.id,
            author: author(from: payload.author.value1),
            kind: PostKind(payload.kind),
            caption: payload.caption,
            imageURL: payload.imageUrl.flatMap { URL(string: $0) },
            feedImageURL: payload.feedImageUrl.flatMap { URL(string: $0) }
                ?? payload.imageUrl.flatMap { URL(string: $0) },
            createdAt: payload.createdAt,
            workout: payload.workout.map { workout(from: $0.value1) },
            meal: payload.meal.map { meal(from: $0.value1) },
            planner: payload.planner.map { planner(from: $0.value1) },
            cookbook: payload.cookbook.map { CookbookPostSummary(name: $0.value1.name, recipeCount: $0.value1.recipeCount) },
            video: payload.video.map { video(from: $0.value1) },
            publishedAt: payload.publishedAt
        )
    }

    private static func comment(
        from payload: Components.Schemas.PostComment
    ) -> PostComment {
        PostComment(
            id: payload.id,
            postID: payload.post,
            author: author(from: payload.author.value1),
            parentID: payload.parent,
            body: payload.body,
            replies: payload.replies.map { reply(from: $0) },
            viewerIsAuthor: payload.viewerIsAuthor,
            createdAt: payload.createdAt
        )
    }

    private static func reply(
        from payload: Components.Schemas.PostReply
    ) -> PostComment {
        PostComment(
            id: payload.id,
            postID: payload.post,
            author: author(from: payload.author.value1),
            parentID: payload.parent,
            body: payload.body,
            // A reply cannot have replies; the server refuses to make one.
            replies: [],
            viewerIsAuthor: payload.viewerIsAuthor,
            createdAt: payload.createdAt
        )
    }

    private static func author(
        from payload: Components.Schemas.PublicRepbaseUser
    ) -> PostAuthor {
        PostAuthor(
            id: payload.id,
            username: payload.username,
            firstName: payload.firstName,
            lastName: payload.lastName,
            photoURL: payload.profilePhotoUrl
        )
    }

    private static func workout(
        from payload: Components.Schemas.PostWorkout
    ) -> PostWorkoutSnapshot {
        PostWorkoutSnapshot(
            title: payload.title,
            workoutType: payload.workoutType,
            performedAt: payload.performedAt,
            durationSeconds: payload.durationSeconds,
            activity: payload.activity,
            exerciseCount: payload.exerciseCount,
            totalSetCount: payload.totalSetCount,
            totalVolumeKg: payload.totalVolumeKg.flatMap { Decimal(string: $0) },
            routeDistanceKm: payload.routeDistanceKm.flatMap { Decimal(string: $0) },
            exercises: payload.exercises.map { exercise in
                PostExerciseLine(
                    id: exercise.id,
                    name: exercise.name,
                    setCount: exercise.setCount,
                    topSetWeightKg: exercise.topSetWeightKg.flatMap { Decimal(string: $0) },
                    topSetReps: exercise.topSetReps
                )
            },
            detailsIncluded: payload.detailsIncluded ?? true
        )
    }

    private static func meal(
        from payload: Components.Schemas.PostMeal
    ) -> PostMealSnapshot {
        PostMealSnapshot(
            name: payload.name,
            date: payload.date,
            totalCalories: FoodDecimal.value(payload.totalCalories),
            totalProteinGrams: FoodDecimal.value(payload.totalProteinGrams),
            totalCarbohydrateGrams: FoodDecimal.value(payload.totalCarbohydrateGrams),
            totalFatGrams: FoodDecimal.value(payload.totalFatGrams),
            entries: payload.entries.map { entry in
                PostFoodLine(
                    id: entry.id,
                    name: entry.name,
                    servings: FoodDecimal.value(entry.servings),
                    totalCalories: FoodDecimal.value(entry.totalCalories)
                )
            },
            cookingInstructions: payload.cookingInstructions,
            entryCount: payload.entryCount,
            detailsIncluded: payload.detailsIncluded ?? true
        )
    }

    private static func planner(
        from payload: Components.Schemas.PostPlannerEntry
    ) -> PostPlannerSnapshot {
        PostPlannerSnapshot(
            kind: payload.kind,
            title: payload.title,
            category: payload.category,
            scheduledDate: payload.scheduledDate,
            scheduledTime: payload.scheduledTime,
            isComplete: payload.isComplete
        )
    }

    // MARK: - Paging

    /// The cursor out of the server's own `next` link.
    ///
    /// Checked against the configured host before it is used, the way the
    /// numbered pages elsewhere are: a `next` pointing somewhere else would
    /// send the token with it.
    private func nextCursor(_ next: String?) throws -> String? {
        guard let next else { return nil }
        guard let url = URL(string: next, relativeTo: configuration.serverURL)?.absoluteURL,
              Self.sameOrigin(url, configuration.serverURL),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let cursor = components.queryItems?
                .first(where: { $0.name == "cursor" })?.value,
              !cursor.isEmpty else {
            throw APIServiceError.untrustedPaginationURL
        }
        return cursor
    }

    /// The same check for the numbered pages comments use.
    ///
    /// Comments are not paged by cursor: a thread is read from the top and
    /// grows at the bottom, so a page number means the same thing on the next
    /// request. `visited` stops a server that answers with a `next` pointing
    /// backwards from looping this forever.
    private func nextPage(
        _ next: String?,
        visited: inout Set<Int>
    ) throws -> Int? {
        guard let next else { return nil }
        guard let url = URL(string: next, relativeTo: configuration.serverURL)?.absoluteURL,
              Self.sameOrigin(url, configuration.serverURL),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let value = components.queryItems?
                .first(where: { $0.name == "page" })?.value,
              let page = Int(value),
              page > 0,
              visited.insert(page).inserted else {
            throw APIServiceError.untrustedPaginationURL
        }
        return page
    }

    private static func sameOrigin(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.scheme?.lowercased() == rhs.scheme?.lowercased()
            && lhs.host?.lowercased() == rhs.host?.lowercased()
            && effectivePort(lhs) == effectivePort(rhs)
    }

    private static func effectivePort(_ url: URL) -> Int? {
        if let port = url.port { return port }
        return url.scheme?.lowercased() == "https" ? 443 : 80
    }
}

// MARK: Private messages

extension SocialAPIRepository {
    private func line(_ dto: Components.Schemas.ChatLine) -> ChatMessage {
        ChatMessage(id: dto.id, senderID: dto.senderId, body: dto.body, createdAt: dto.createdAt)
    }

    func inbox(before: Int?) async throws -> ChatBatch<ChatConversation> {
        switch try await client.directInbox(query: .init(before: before.map { Int64($0) })) {
        case .ok(let response):
            let page = try response.body.json
            return ChatBatch(items: page.results.map { entry in
                ChatConversation(peer: PostAuthor(id: entry.peerId, username: entry.username, firstName: "", lastName: ""),
                                 latest: line(entry.latest), unread: entry.unread)
            }, hasMore: page.hasMore)
        case .undocumented(let code, _):
            throw APIServiceError.undocumentedStatus(code)
        }
    }

    func history(peer: Int, before: Int? = nil, after: Int? = nil) async throws -> ChatBatch<ChatMessage> {
        switch try await client.directHistory(
            path: .init(peerId: peer),
            query: .init(after: after.map { Int64($0) }, before: before.map { Int64($0) })
        ) {
        case .ok(let response):
            let page = try response.body.json
            return ChatBatch(items: page.results.map(line), hasMore: page.hasMore)
        case .undocumented(let code, _):
            throw APIServiceError.undocumentedStatus(code)
        }
    }

    func sendMessage(peer: Int, text: String, key: UUID) async throws -> ChatMessage {
        switch try await client.directSend(path: .init(peerId: peer), body: .json(.init(clientId: key.uuidString, body: text))) {
        case .created(let response):
            return line(try response.body.json)
        case .undocumented(let code, _):
            throw APIServiceError.undocumentedStatus(code)
        }
    }

    func readMessages(peer: Int, through: Int) async throws {
        switch try await client.directRead(path: .init(peerId: peer), body: .json(.init(through: Int64(through)))) {
        case .noContent: return
        case .undocumented(let code, _): throw APIServiceError.undocumentedStatus(code)
        }
    }

    func reportMessage(id: Int) async throws {
        switch try await client.directReport(path: .init(messageId: id)) {
        case .noContent: return
        case .undocumented(let code, _): throw APIServiceError.undocumentedStatus(code)
        }
    }
}
