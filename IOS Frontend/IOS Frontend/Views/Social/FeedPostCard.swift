//
//  FeedPostCard.swift
//  IOS Frontend
//
//  A post in the media-first feed: watch it, then try it.
//

import AVFoundation
import SwiftUI

/// The feed's player, drawn without controls. `VideoPlayer` brings a
/// scrubber and a transport bar, which belong on a screen for watching one
/// clip and not on a card in a list of them.
private struct FeedPlayerSurface: UIViewRepresentable {
    let player: AVPlayer

    final class Surface: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer } // swiftlint:disable:this force_cast
    }

    func makeUIView(context: Context) -> Surface {
        let view = Surface()
        view.playerLayer.videoGravity = .resizeAspectFill
        view.playerLayer.player = player
        return view
    }

    func updateUIView(_ view: Surface, context: Context) {
        if view.playerLayer.player !== player { view.playerLayer.player = player }
    }

    static func dismantleUIView(_ view: Surface, coordinator: ()) {
        view.playerLayer.player = nil
    }
}

/// One active clip per feed. Only the media handles tap gestures, leaving
/// buttons, profile links and the attachment independent of playback.
struct FeedPostCard: View {
    let post: FeedPost
    let timeOfDay: HomeTimeOfDay
    var openComments: () -> Void
    var openAuthor: (Int) -> Void
    var openPost: () -> Void
    /// Raises the workout or recipe sheet.
    var openAttachment: () -> Void
    /// Raises the takes of this post.
    var openTakes: () -> Void
    var coverChanged: (Bool) -> Void
    @State private var heartPulse = false
    @Environment(\.dynamicTypeSize) private var typeSize

    @Environment(SocialStore.self) private var store
    @Environment(FeedPlaybackCoordinator.self) private var playback
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var reportingPost: FeedPost?

    private var shown: RepostedPost { post.displayed }
    private var clip: PostVideoMedia? {
        guard post.isPublished, let video = shown.video, video.canPlay else { return nil }
        return video
    }
    private var posterURL: URL? { clip?.thumbnailURL ?? shown.feedImageURL ?? shown.imageURL }
    private var isActive: Bool { playback.activePostID == shown.id }
    private var hasMedia: Bool { clip != nil || posterURL != nil }

    private var hasAttachment: Bool { shown.workout != nil || shown.meal != nil }
    private var canTry: Bool { hasAttachment && post.repostOf == nil && !post.viewerIsAuthor && post.isPublished }
    private var hasTakes: Bool { post.takeCount > 0 || post.viewerCanTake }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if post.repostOf != nil {
                Label("\(post.author.displayName) reposted", systemImage: "arrow.2.squarepath")
                    .font(.community(.caption, weight: .semibold))
                    .foregroundStyle(timeOfDay.canvasSecondaryText)
                    .lineLimit(1)
            }
            if let message = post.publicationMessage {
                Label(message, systemImage: post.moderationStatus == "rejected" ? "exclamationmark.shield" : "clock")
                    .font(.community(.footnote))
                    .foregroundStyle(timeOfDay.canvasSecondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            media
            if hasAttachment {
                SaveAttachmentButton(post: post, timeOfDay: timeOfDay, coverChanged: coverChanged)
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
            }
            if post.kind == .media {
                MediaBookmarkButton(post: post)
            }
            if hasTakes || canTry {
                HStack(spacing: 8) {
                    if canTry { triedRow }
                    if hasTakes { takesRow }
                }
                .padding(.horizontal, 10)
            }
        }
        .padding(.horizontal, 8)
        .padding(.bottom, 12)
        .onChange(of: reportingPost != nil) { _, value in coverChanged(value) }
        .sheet(item: $reportingPost) { target in
            PostReportSheet(post: target, timeOfDay: timeOfDay)
        }
    }

    // MARK: The media, and the words over it

    private var media: some View {
        ZStack {
            ZStack {
                backdrop
                LinearGradient(
                    stops: [
                        .init(color: .black.opacity(0.38), location: 0),
                        .init(color: .clear, location: 0.28),
                        .init(color: .black.opacity(0.12), location: 0.46),
                        .init(color: .black.opacity(0.9), location: 1)
                    ], startPoint: .top, endPoint: .bottom
                )
                playbackIndicator
            }
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { likeOnce() }
            .onTapGesture { tapMedia() }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(mediaAction)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { tapMedia() }
            VStack(spacing: 0) {
                topRow
                Spacer(minLength: 8)
                HStack(alignment: .bottom, spacing: 8) {
                    VStack(alignment: .leading, spacing: 14) {
                        if !hasMedia, hasAttachment { attachmentHeadline }
                        words
                        if hasMedia, hasAttachment { attachmentRow }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    actions
                }
            }
            .padding(.leading, 16)
            .padding(.trailing, 10)
            .padding(.vertical, 16)
        }
        .containerRelativeFrame(.vertical) { height, _ in
            let controls: CGFloat = (hasAttachment ? 54 : 0) + (canTry || hasTakes ? 44 : 0)
            return max(typeSize.isAccessibilitySize ? 600 : 380, height - controls - 84)
        }
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .accessibilityElement(children: .contain)
    }

    private var mediaAction: LocalizedStringKey {
        guard clip != nil else { return "Open post" }
        if playback.failedPostIDs.contains(shown.id) { return "Retry" }
        return isActive && !playback.pausedByReader ? "Pause" : "Play video"
    }

    private func tapMedia() {
        if clip != nil { playback.toggle(postID: shown.id) } else { openPost() }
    }

    private func likeOnce() {
        guard post.isPublished, !store.isLikePending(post) else { return }
        heartPulse = true
        Task {
            try? await Task.sleep(for: .milliseconds(550))
            heartPulse = false
        }
        if !post.viewerHasLiked { Task { await store.toggleLike(post) } }
    }

    @ViewBuilder
    private var playbackIndicator: some View {
        Group {
            if heartPulse {
                Image(systemName: "heart.fill")
                    .font(.system(size: 78, weight: .bold))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.24), radius: 10, y: 3)
                    .transition(reduceMotion ? .opacity : .scale.combined(with: .opacity))
            } else if clip != nil {
                if playback.failedPostIDs.contains(shown.id) {
                    Label("Retry", systemImage: "arrow.clockwise")
                        .padding(12).background(.black.opacity(0.6), in: Capsule())
                } else if !isActive || playback.pausedByReader {
                    Image(systemName: "play.fill").font(.title2)
                        .frame(width: 64, height: 64).background(.black.opacity(0.42), in: Circle())
                } else if playback.isBuffering {
                    ProgressView().tint(.white).controlSize(.large)
                }
            }
        }
        .foregroundStyle(.white)
        .animation(reduceMotion ? nil : .spring(duration: 0.3), value: heartPulse)
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private var backdrop: some View {
        if let posterURL {
            // The poster stays under the player, so a clip that is still
            // buffering shows its first frame rather than a black box.
            Color.black.overlay {
                RemoteImage(url: posterURL, maxPixel: 1100) {
                    Color.black
                } failure: {
                    Color.black
                }
                .scaledToFill()
            }
            .overlay {
                if isActive, clip != nil {
                    FeedPlayerSurface(player: playback.player)
                        .transition(reduceMotion ? .identity : .opacity)
                }
            }
            .clipped()
            .accessibilityHidden(true)
        } else if isActive, clip != nil {
            Color.black.overlay { FeedPlayerSurface(player: playback.player) }.clipped()
        } else {
            RytivoPhotoBackground(
                asset: shown.meal == nil ? TrainingPhoto.asset(for: shown.workout?.plannedActivity) : "SunriseFoodPhoto",
                radius: 0, emphasizesPhoto: true
            )
        }
    }

    private var topRow: some View {
        HStack(alignment: .top, spacing: 8) {
            if let kindLabel {
                Text(kindLabel)
                    .font(.community(size: 11, weight: .bold))
                    .textCase(.uppercase)
                    .kerning(0.6)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.black.opacity(0.45), in: Capsule())
            }
            Spacer(minLength: 0)
            VStack(alignment: .trailing, spacing: 8) {
                if let clip {
                    Text(Duration.milliseconds(clip.durationMilliseconds),
                         format: .time(pattern: .minuteSecond))
                        .font(.community(size: 11, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(.black.opacity(0.45), in: Capsule())
                        .accessibilityLabel("Video")
                    if isActive {
                        Button {
                            playback.isMuted.toggle()
                        } label: {
                            Image(systemName: playback.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 44, height: 44)
                                .background(.black.opacity(0.45), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(playback.isMuted ? "Unmute" : "Mute")
                    }
                }
            }
        }
    }

    private var kindLabel: LocalizedStringKey? {
        if post.isTake { return "Your take" }
        if shown.workout != nil { return "Workout" }
        if shown.meal != nil { return "Recipe" }
        return nil
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                avatar
                VStack(alignment: .leading, spacing: 1) {
                    Text(shown.author.displayName)
                        .font(.community(.subheadline, weight: .bold))
                        .lineLimit(1)
                    HStack(spacing: 4) {
                        Text(verbatim: "@\(shown.author.username)").lineLimit(1)
                        Text(verbatim: "·")
                        Text(shown.displayDate, format: .relative(presentation: .numeric)).lineLimit(1)
                    }
                    .font(.community(.caption))
                    .opacity(0.85)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { openAuthor(shown.author.id) }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityHint("Opens this person's profile")

            if !shown.caption.isEmpty {
                Button(action: openPost) {
                    Text(shown.caption)
                        .font(.community(.subheadline, weight: .semibold))
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .buttonStyle(.plain)
                .accessibilityHint("Open post")
            }
            if let recommendation = post.recommendation, !post.viewerIsAuthor {
                Text(recommendation.label)
                    .font(.community(.caption))
                    .opacity(0.85)
                    .lineLimit(1)
            }
            if let sound = post.sound {
                Label {
                    // The sound's own name and its owner's: nothing to
                    // translate, and nothing to build a sentence from.
                    Text(verbatim: "\(sound.title) · \(sound.ownerName)")
                } icon: {
                    Image(systemName: "music.note")
                }
                .font(.community(.caption))
                .lineLimit(1)
                .opacity(0.9)
            }
            if let source = post.source {
                Label {
                    if let name = source.authorName {
                        Text("Your take on \(name)")
                    } else {
                        Text("Original no longer available")
                    }
                } icon: {
                    Image(systemName: "arrow.triangle.2.circlepath")
                }
                .font(.community(.caption, weight: .semibold))
                .lineLimit(1)
            }
        }
        .foregroundStyle(.white)
        .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
    }

    @ViewBuilder
    private var avatar: some View {
        let initials = Text(shown.author.initials)
            .font(.community(.footnote, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 40, height: 40)
            .background(RepbasePalette.caramel.opacity(0.85), in: Circle())
        if let photo = shown.author.photoURL, let url = URL(string: photo) {
            RemoteImage(url: url, maxPixel: 132) { initials } failure: { initials }
                .scaledToFill()
                .frame(width: 40, height: 40)
                .clipShape(Circle())
        } else {
            initials
        }
    }

    private var actions: some View {
        VStack(spacing: 6) {
            if post.isPublished {
                action(
                    symbol: post.viewerHasLiked ? "heart.fill" : "heart",
                    count: post.likeCount,
                    tint: post.viewerHasLiked ? Color(hex: 0xE0446B) : .white,
                    label: post.viewerHasLiked
                        ? String(localized: "Unlike", bundle: .app, locale: .app)
                        : String(localized: "Like", bundle: .app, locale: .app, comment: "Button that likes a post")
                ) { Task { await store.toggleLike(post) } }
                .disabled(store.isLikePending(post))
                action(
                    symbol: "bubble.left", count: post.commentCount, tint: .white,
                    label: String(localized: "Comments", bundle: .app, locale: .app),
                    perform: openComments
                )
                action(
                    symbol: "arrow.2.squarepath", count: post.repostCount,
                    tint: post.viewerHasReposted ? Color(hex: 0x78E4B0) : .white,
                    label: post.viewerHasReposted
                        ? String(localized: "Undo repost", bundle: .app, locale: .app)
                        : String(localized: "Repost", bundle: .app, locale: .app)
                ) { Task { await store.toggleRepost(post) } }
                ShareLink(item: post.socialShareText) {
                    Image(systemName: "paperplane")
                        .font(.system(size: 23, weight: .semibold))
                        .frame(width: 44, height: 44)
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Share")
            }
            if post.viewerIsAuthor || post.offersModeration {
                PostOptionsMenu(post: post, report: { reportingPost = post }) {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
            }
        }
        .shadow(color: .black.opacity(0.55), radius: 4, y: 1)
        .sensoryFeedback(.impact(weight: .light), trigger: post.viewerHasLiked) { _, liked in liked }
    }

    private func action(
        symbol: String, count: Int, tint: Color, label: String, perform: @escaping () -> Void
    ) -> some View {
        Button(action: perform) {
            VStack(spacing: 2) {
                Image(systemName: symbol)
                    .font(.system(size: 25, weight: .semibold))
                    .foregroundStyle(tint)
                if count > 0 {
                    Text(count, format: .number.notation(.compactName))
                        .font(.community(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityValue(count > 0 ? Text(count, format: .number) : Text(verbatim: ""))
    }

    /// Who else made this, and the way in to making it yours.
    private var takesRow: some View {
        Button(action: openTakes) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 13, weight: .semibold))
                if post.takeCount > 0 {
                    Text("\(post.takeCount) takes")
                } else {
                    Text("Post your take")
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
            }
            .font(.community(.footnote, weight: .semibold))
            .foregroundStyle(timeOfDay.canvasSecondaryText)
            .padding(.horizontal, 6)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: What can be tried

    private var attachmentHeadline: some View {
        Button(action: openAttachment) {
            VStack(alignment: .leading, spacing: 8) {
                Text(shown.workout?.title ?? shown.meal?.name ?? "")
                    .font(.community(.largeTitle, weight: .bold))
                    .lineLimit(3)
                    .minimumScaleFactor(0.7)
                HStack(spacing: 8) {
                    summary
                    Image(systemName: "chevron.right").font(.caption.bold())
                }
                .font(.community(.subheadline, weight: .semibold))
                .padding(.horizontal, 14)
                .frame(minHeight: 44)
                .background(.white.opacity(0.2), in: Capsule())
            }
            .multilineTextAlignment(.leading)
            .foregroundStyle(.white)
        }
        .buttonStyle(.plain)
    }

    private var attachmentRow: some View {
        Button(action: openAttachment) {
            HStack(spacing: 10) {
                Image(systemName: shown.workout != nil ? "dumbbell.fill" : "fork.knife")
                VStack(alignment: .leading, spacing: 2) {
                    Text(shown.workout?.title ?? shown.meal?.name ?? "")
                        .font(.community(.subheadline, weight: .bold))
                    summary.font(.community(.caption))
                }
                .lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption.bold())
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .frame(minHeight: 54)
            .background(.white.opacity(0.18), in: RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain)
        .accessibilityHint(shown.workout != nil ? "Opens the workout" : "Opens the recipe")
    }

    /// "I tried this": the reader's own word, said by this tap and nothing else.
    private var triedRow: some View {
        Button {
            Task { await store.toggleTried(post) }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: post.viewerHasTried ? "checkmark.circle.fill" : "checkmark.circle")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(post.viewerHasTried ? timeOfDay.accent : timeOfDay.canvasSecondaryText)
                Text(post.viewerHasTried ? "You tried this" : "I tried this")
                if post.triedCount > 0 && !hasTakes {
                    Text(verbatim: "·")
                    Text("\(post.triedCount) tried this")
                }
                Spacer(minLength: 0)
            }
            .font(.community(.footnote, weight: .semibold))
            .foregroundStyle(timeOfDay.canvasSecondaryText)
            .padding(.horizontal, 6)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(store.triedPending.contains(post.id))
        .accessibilityAddTraits(post.viewerHasTried ? .isSelected : [])
    }

    @ViewBuilder
    private var summary: some View {
        if let workout = shown.workout {
            if workout.exerciseCount == 0, let activity = workout.plannedActivity {
                Text(activity.title)
            } else {
                HStack(spacing: 4) {
                    Text("\(workout.exerciseCount) exercises")
                    Text(verbatim: "·")
                    Text("\(workout.totalSetCount) sets")
                }
            }
        } else if let meal = shown.meal {
            Text("\(NSDecimalNumber(decimal: meal.totalCalories).intValue) kcal")
        }
    }
}

/// The same actions on a post, its detail sheet, and search/profile cards.
/// Scheduling always uses the returned private template, even on a repost.
struct SaveAttachmentButton: View {
    let post: FeedPost
    let timeOfDay: HomeTimeOfDay
    var coverChanged: (Bool) -> Void = { _ in }

    @Environment(SocialStore.self) private var store
    @Environment(SocialProfileStore.self) private var profile
    @Environment(WorkoutStore.self) private var workouts
    @Environment(FoodTrackingStore.self) private var food
    @Environment(AuthenticationStore.self) private var authentication
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var choosingCookbook = false
    @State private var viewingLibrary = false
    @State private var selectedDay: Date?

    private var id: Int { post.attachmentID }
    private var isWorkout: Bool { post.displayed.workout != nil }
    private var saving: Bool {
        isWorkout ? store.isSavingWorkout(from: id) : store.isSavingMeal(from: id)
    }

    var body: some View {
        if post.offersWorkoutToSave(viewerID: profile.viewerID) || post.offersMealToSave(viewerID: profile.viewerID) {
            VStack(alignment: .leading, spacing: 6) {
                let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
                layout {
                    saveButton
                    if isWorkout { dayButtons }
                }
                .disabled(saving)
                if let message = store.saveErrors[id] {
                    Text(message)
                        .font(.community(.footnote))
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                } else if let day = selectedDay, !Calendar.current.isDateInToday(day), scheduled(day),
                          let name = post.displayed.workout?.title {
                    Text("\(name) added to \(day.formatted(.dateTime.weekday(.wide).month(.abbreviated).day().locale(.app))).")
                        .font(.community(.footnote))
                        .foregroundStyle(timeOfDay.canvasSecondaryText)
                }
            }
            .onChange(of: choosingCookbook || viewingLibrary) { _, covered in coverChanged(covered) }
            .sheet(isPresented: $choosingCookbook) {
                NavigationStack {
                    recipePicker
                }
            }
            .sheet(isPresented: $viewingLibrary, onDismiss: {
                Task { await store.refreshAttachment(id) }
            }) {
                NavigationStack {
                    if isWorkout { SavedWorkoutsView() } else { SavedMealsView(referenceDate: Date()) }
                }
            }
        }
    }

    @ViewBuilder
    private var recipePicker: some View {
        if food.isLoading {
            ProgressView("Loading…")
        } else if !food.isConnected {
            VStack(spacing: 16) {
                Text(food.errorMessage ?? SaveFailure.notConnected)
                    .multilineTextAlignment(.center)
                Button("Retry") {
                    Task {
                        guard let token = authentication.token, !food.isLoading, !food.isConnected else { return }
                        await food.connect(configuration: authentication.configuration, token: token)
                    }
                }
                .buttonStyle(.borderedProminent)
                Button("Cancel") { choosingCookbook = false }
            }
            .padding()
        } else {
            CookbookPickerView(failureMessage: { store.saveErrors[id] }) { book in
                await store.saveMeal(from: post, viewerID: profile.viewerID, cookbookID: book.id)
            }
        }
    }

    private var saveButton: some View {
        let saved = post.viewerHasSaved && (store.saveErrors[id] == nil || (isWorkout && selectedDay != nil))
        let title: LocalizedStringKey = saved ? "Saved" : isWorkout ? "Save workout" : "Save recipe"
        return Button {
            if saved {
                viewingLibrary = true
            } else if isWorkout {
                selectedDay = nil
                Task { await store.saveWorkout(from: post, viewerID: profile.viewerID) }
            } else {
                choosingCookbook = true
            }
        } label: {
            HStack(spacing: 6) {
                if saving && selectedDay == nil {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: saved ? "bookmark.fill" : "bookmark")
                }
                Text(title)
            }
            .font(.community(.footnote, weight: .bold))
            .multilineTextAlignment(.center)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 46)
            .foregroundStyle(timeOfDay.primaryText)
            .background(timeOfDay.surfaceRaised, in: Capsule())
            .overlay { Capsule().strokeBorder(timeOfDay.border, lineWidth: 1) }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("social.save.\(id)")
    }

    private func scheduled(_ day: Date) -> Bool {
        guard let copy = store.savedWorkoutIDs[id] else { return false }
        return workouts.isScheduled(templateID: copy, on: day)
    }

    private func add(_ day: Date) {
        selectedDay = day
        Task { await store.saveWorkout(from: post, viewerID: profile.viewerID, on: day) }
    }

    private var dayButtons: some View {
        let added = scheduled(Date())
        return HStack(spacing: 0) {
            Button { add(Date()) } label: {
                HStack(spacing: 5) {
                    if saving && selectedDay != nil {
                        ProgressView().tint(timeOfDay.onPrimaryAction).controlSize(.small)
                    } else {
                        Image(systemName: added ? "checkmark" : "calendar.badge.plus")
                    }
                    Text(added ? "Added today" : "Add to today")
                }
                .padding(.leading, 10)
                .padding(.trailing, 5)
                .frame(maxWidth: .infinity, minHeight: 46)
                .contentShape(Rectangle())
            }
            .disabled(added)
            .accessibilityIdentifier("social.addToday.\(id)")
            Rectangle().fill(timeOfDay.onPrimaryAction.opacity(0.35)).frame(width: 1, height: 20)
            Menu {
                ForEach(1...WorkoutPlanningWindow.daysAhead, id: \.self) { offset in
                    let day = WorkoutPlanningWindow.day(offset, from: Date(), calendar: .current)
                    Button { add(day) } label: {
                        Text(day, format: .dateTime.weekday(.wide).month(.abbreviated).day().locale(.app))
                        if scheduled(day) { Image(systemName: "checkmark") }
                    }
                    .disabled(scheduled(day))
                }
            } label: {
                Image(systemName: "chevron.down").frame(width: 44, height: 46).contentShape(Rectangle())
            }
            .accessibilityLabel("Add to a day")
        }
        .font(.community(.footnote, weight: .bold))
        .foregroundStyle(timeOfDay.onPrimaryAction)
        .background(timeOfDay.primaryActionSurface, in: Capsule())
        .buttonStyle(.plain)
    }
}
