import XCTest
@testable import AccountSafety

final class PostCompositionTests: XCTestCase {
    private func item(_ kind: PostKind, id: Int = 42) -> PostCandidate {
        PostCandidate(kind: kind, sourceID: id, title: "Example", subtitle: "")
    }

    func testPhotoVideoAndCombinedPostDoNotNeedACaptionOrLog() throws {
        for (photo, video) in [(true, false), (false, true), (true, true)] {
            let post = try XCTUnwrap(PostComposition().submission(hasPhoto: photo, hasVideo: video, isTake: false))
            XCTAssertEqual(post.kind, .media)
            XCTAssertNil(post.sourceID)
            XCTAssertEqual(post.caption, "")
            XCTAssertFalse(post.showsWeights)
            XCTAssertEqual(post.cookingInstructions, "")
        }
    }

    func testEmptyAndCaptionAloneCannotSubmit() {
        var draft = PostComposition()
        XCTAssertNil(draft.submission(hasPhoto: false, hasVideo: false, isTake: false))
        draft.caption = "Morning run"
        XCTAssertNil(draft.submission(hasPhoto: false, hasVideo: false, isTake: false))
    }

    func testDetachKeepsCaptionAndAudienceButRemovesSourceAndInstructions() throws {
        var draft = PostComposition(attachment: item(.meal))
        draft.visibility = .followers
        draft.caption = "  Lunch  "
        draft.cookingInstructions = "  Add basil.  "
        let meal = try XCTUnwrap(draft.submission(hasPhoto: true, hasVideo: false, isTake: false))
        XCTAssertEqual(meal.cookingInstructions, "Add basil.")
        draft.attach(nil)
        let media = try XCTUnwrap(draft.submission(hasPhoto: true, hasVideo: false, isTake: false))
        XCTAssertNil(media.sourceID)
        XCTAssertEqual(media.kind, .media)
        XCTAssertEqual(media.caption, "Lunch")
        XCTAssertEqual(media.visibility, .followers)
        XCTAssertEqual(media.cookingInstructions, "")
        XCTAssertNil(draft.submission(hasPhoto: false, hasVideo: false, isTake: false))
    }

    func testSwitchingRecordsDoesNotCopyRecipeOrResetWeightPrivacy() throws {
        var draft = PostComposition(attachment: item(.meal))
        draft.cookingInstructions = "Chop onions"
        draft.attach(item(.meal, id: 43))
        XCTAssertTrue(draft.cookingInstructions.isEmpty)
        draft.attach(item(.workout))
        draft.showsWeights = false
        draft.attach(item(.workout, id: 44))
        let post = try XCTUnwrap(draft.submission(hasPhoto: false, hasVideo: true, isTake: false))
        XCTAssertEqual(post.kind, .workout)
        XCTAssertEqual(post.sourceID, 44)
        XCTAssertFalse(post.showsWeights)
        XCTAssertTrue(post.cookingInstructions.isEmpty)
    }

    func testSharingFromALogWithoutMediaStillUsesTheSelectedRecord() throws {
        for kind in [PostKind.meal, .workout, .planner] {
            let draft = PostComposition(attachment: item(kind))
            let post = try XCTUnwrap(draft.submission(hasPhoto: false, hasVideo: false, isTake: false))
            XCTAssertEqual(post.kind, kind)
            XCTAssertEqual(post.sourceID, 42)
            XCTAssertEqual(post.showsWeights, kind == .workout)
        }
    }

    func testTakesCanUseMediaOrMealsButNeverAPlannerEntry() {
        var draft = PostComposition()
        draft.visibility = .privateToMe
        XCTAssertEqual(draft.submission(hasPhoto: false, hasVideo: true, isTake: true)?.visibility, .privateToMe)
        draft.attach(item(.meal))
        XCTAssertNotNil(draft.submission(hasPhoto: false, hasVideo: false, isTake: true))
        draft.attach(item(.planner))
        XCTAssertNil(draft.submission(hasPhoto: true, hasVideo: false, isTake: true))
    }
}
