import AVFoundation
import AVKit
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct PostComposerView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(SocialStore.self) private var social
    private enum Field: Hashable { case caption, instructions }
    @FocusState private var editing: Field?

    struct TakeTarget: Identifiable, Hashable {
        let id: Int
        let authorName: String
    }

    private let takeOf: TakeTarget?
    private let lockedSource: PostSource?
    private let fixedSubject: Bool
    private let theme = HomeTimeOfDay.current
    private static let captionLimit = 300
    private static let instructionsLimit = 4000

    @State private var draft: PostComposition
    @State private var pickingSource: PostSource?
    @State private var choosingSource = false
    @State private var confirmingDiscard = false
    @State private var pickedMedia: PhotosPickerItem?
    @State private var mediaFilter: PHPickerFilter = .any(of: [.images, .videos])
    @State private var showingLibrary = false
    @State private var showingCamera = false
    @State private var cameraAllowsVideo = false
    @State private var cameraResult: PostCameraView.Result?
    @State private var cameraMessage: String?
    @State private var isOpeningCamera = false
    @State private var framing: PendingPhoto?
    @State private var photo: DraftPhoto?
    @State private var videoDraft: PostVideoDraft?
    @State private var importing: ImportKind?
    @State private var importTask: Task<Void, Never>?
    @State private var importError: String?
    @State private var pendingVideoPostID: Int?
    @State private var pendingVideoPostIsEmpty = false

    /// Keep the original for a new crop, and the actual upload for preview.
    private struct DraftPhoto {
        let original: UIImage
        let preview: UIImage
        let jpeg: Data
    }

    private enum ImportKind { case photo, video }

    init(takeOf: TakeTarget? = nil) {
        self.takeOf = takeOf
        lockedSource = nil
        fixedSubject = false
        _draft = State(initialValue: PostComposition())
    }

    init(source: PostSource) {
        takeOf = nil
        lockedSource = source
        fixedSubject = false
        _draft = State(initialValue: PostComposition())
    }

    init(kind: PostKind, sourceID: Int, subject: String) {
        takeOf = nil
        lockedSource = nil
        fixedSubject = true
        _draft = State(initialValue: PostComposition(attachment: PostCandidate(
            kind: kind, sourceID: sourceID, title: subject, subtitle: ""
        )))
    }

    private var hasContent: Bool {
        photo != nil || videoDraft != nil || draft.attachment != nil
    }

    private var hasEdits: Bool {
        photo != nil || videoDraft != nil || (!fixedSubject && draft.attachment != nil)
            || !draft.caption.isEmpty || !draft.cookingInstructions.isEmpty
    }

    private var submission: PostComposition.Submission? {
        draft.submission(hasPhoto: photo != nil, hasVideo: videoDraft != nil, isTake: takeOf != nil)
    }

    // Screenshot fixtures have no account. Render the connected layout,
    // but block interaction and submission from these fixtures.
    private var isPreview: Bool {
#if DEBUG
        ProcessInfo.processInfo.environment["REPBASE_SOCIAL_PREVIEW"]?.hasPrefix("compose") == true
#else
        false
#endif
    }

    private var canPost: Bool {
        !isPreview && submission != nil && social.isConnected && !social.isPosting && importing == nil
            && !isOpeningCamera
            && importError == nil && framing == nil && !showingLibrary && !showingCamera
            && (pendingVideoPostID == nil || videoDraft != nil)
    }

    var body: some View {
        content
            .homeTimeScreen(theme)
            .interactiveDismissDisabled(social.isPosting || isOpeningCamera || hasEdits)
            .overlay {
                if social.isPosting { postingOverlay(timeOfDay: theme) }
            }
            .task {
                if pendingVideoPostID == nil { social.clearError() }
#if DEBUG
                loadPreviewIfNeeded()
#endif
            }
            .onDisappear {
                // A camera or crop cover hides the parent too. Keep the draft
                // alive while either is presented.
                guard !showingCamera, framing == nil, !showingLibrary else { return }
                importTask?.cancel()
                videoDraft?.discard()
            }
            .onChange(of: pickedMedia) { _, item in
                guard let item else { return }
                pickedMedia = nil
                let types = item.supportedContentTypes
                if types.contains(where: { $0.conforms(to: .movie) }) &&
                    !types.contains(where: { $0.conforms(to: .livePhoto) }) {
                    importVideo(item: item)
                } else if pendingVideoPostID == nil {
                    importPhoto(item: item)
                }
            }
            .photosPicker(isPresented: $showingLibrary, selection: $pickedMedia,
                          matching: mediaFilter, preferredItemEncoding: .current)
            .fullScreenCover(isPresented: $showingCamera, onDismiss: finishCamera) {
                PostCameraView(allowsVideo: cameraAllowsVideo) { result in
                    cameraResult = result
                    showingCamera = false
                }.ignoresSafeArea()
            }
            .fullScreenCover(item: $framing) { pending in
                PhotoCropperView(
                    image: pending.image,
                    onCancel: { framing = nil },
                    onUse: { data in
                        framing = nil
                        setPhoto(original: pending.image, jpeg: data)
                    }
                )
            }
            .confirmationDialog("Share from your log", isPresented: $choosingSource, titleVisibility: .visible) {
                ForEach(PostSource.allCases.filter { takeOf == nil || $0 != .planner }) { source in
                    Button(source.title) { pickingSource = source }
                }
                Button("Cancel", role: .cancel) {}
            }
            .sheet(item: $pickingSource) { source in
                PostAttachmentPicker(source: source, selectedID: draft.attachment?.id) {
                    pickingSource = nil
                } onChoose: { item in
                    attach(item)
                    pickingSource = nil
                }
            }
            .confirmationDialog("Discard draft?", isPresented: $confirmingDiscard, titleVisibility: .visible) {
                Button("Discard draft", role: .destructive) { dismiss() }
                Button("Keep editing", role: .cancel) {}
            }
    }

    @ViewBuilder private var content: some View {
        if !hasContent, let lockedSource {
            PostAttachmentPicker(source: lockedSource, selectedID: nil, onCancel: close, onChoose: attach)
        } else {
            VStack(spacing: 0) {
                header
                if let takeOf {
                    Label("Your take on \(takeOf.authorName)", systemImage: "arrow.triangle.2.circlepath")
                        .font(.community(.subheadline, weight: .semibold))
                        .padding(.bottom, 8)
                }
                if hasContent {
                    review
                    shareBar
                } else {
                    feedback
                        .padding(.horizontal, RepbaseDesign.pageInset)
                    PostMediaEntryView(
                        pickedMedia: $pickedMedia,
                        message: cameraMessage,
                        onAttach: { choosingSource = true }
                    )
                    .disabled(importing != nil || isOpeningCamera)
                }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Button(action: close) {
                Image(systemName: "xmark")
                    .frame(width: 44, height: 44)
                    .background(theme.selectorSurface, in: Circle())
            }
            .accessibilityLabel("Cancel")
            .disabled(social.isPosting || isOpeningCamera)
            Spacer(minLength: 0)
            Text(composerTitle)
                .font(.community(.headline, weight: .bold))
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            if !hasContent && UIImagePickerController.isSourceTypeAvailable(.camera) {
                Button {
                    Task { await openCamera() }
                } label: {
                    ZStack {
                        Circle().fill(theme.primaryActionSurface)
                        if isOpeningCamera {
                            ProgressView().tint(theme.onPrimaryAction)
                        } else {
                            Image(systemName: "camera.fill").foregroundStyle(theme.onPrimaryAction)
                        }
                    }
                    .frame(width: 44, height: 44)
                }
                .disabled(importing != nil || isOpeningCamera)
                .accessibilityLabel("Open camera")
                .accessibilityIdentifier("post.camera")
            } else if editing != nil {
                Button("Done") { editing = nil }
                    .frame(minWidth: 44, minHeight: 44)
            } else {
                Color.clear.frame(width: 44, height: 44)
            }
        }
        .buttonStyle(.plain)
        .font(.community(.subheadline, weight: .semibold))
        .padding(.horizontal, RepbaseDesign.pageInset)
        .padding(.vertical, 8)
    }

    private func close() {
        if hasEdits && pendingVideoPostID == nil {
            confirmingDiscard = true
        } else {
            dismiss()
        }
    }

    private var review: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                mediaPreview
                captionField
                attachmentRow
                if draft.attachment?.kind == .workout {
                    weightsSection(timeOfDay: theme)
                } else if draft.attachment?.kind == .meal {
                    instructionsSection(timeOfDay: theme)
                }
            }
            .disabled(pendingVideoPostID != nil || social.isPosting || importing != nil || isOpeningCamera)
            .padding(.horizontal, RepbaseDesign.pageInset)
            .padding(.vertical, 10)
        }
        .scrollIndicators(.hidden)
        .scrollDismissesKeyboard(.interactively)
    }

    private var captionField: some View {
        VStack(alignment: .trailing, spacing: 6) {
            TextField(
                "Caption", text: $draft.caption,
                prompt: Text("Write a caption…").foregroundStyle(theme.primaryText.opacity(0.64)),
                axis: .vertical
            )
            .focused($editing, equals: .caption)
            .lineLimit(2...6)
            .font(.community(.body))
            .textInputAutocapitalization(.sentences)
            .accessibilityLabel("Caption")
            .accessibilityIdentifier("post.caption")
            .onChange(of: draft.caption) { _, value in
                if value.count > Self.captionLimit {
                    draft.caption = String(value.prefix(Self.captionLimit))
                }
            }
            if !draft.caption.isEmpty {
                Text("\(draft.caption.count)/\(Self.captionLimit)")
                    .font(.community(.caption2).monospacedDigit())
                    .foregroundStyle(theme.secondaryText)
            }
        }
        .padding(16)
        .background(theme.selectorSurface.opacity(0.62), in: RoundedRectangle(cornerRadius: 18))
    }

    private var shareBar: some View {
        VStack(spacing: 10) {
            feedback
            if let pendingVideoPostID {
                retryControls(postID: pendingVideoPostID)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    audience.fixedSize(horizontal: true, vertical: false)
                    shareButton
                }
                VStack(spacing: 8) {
                    audience
                    shareButton
                }
            }
        }
        .padding(.horizontal, RepbaseDesign.pageInset)
        .padding(.vertical, 12)
        .background(theme.surface)
        .overlay(alignment: .top) { Divider() }
    }

    private var audience: some View {
        Menu {
            Picker("Who can see it", selection: $draft.visibility) {
                ForEach(PostVisibility.allCases) { level in
                    Label(level.title, systemImage: level.symbol).tag(level)
                }
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: draft.visibility.symbol)
                Text(draft.visibility.title)
                Image(systemName: "chevron.down").font(.community(.caption2, weight: .bold))
            }
            .font(.community(.subheadline, weight: .semibold))
            .foregroundStyle(theme.primaryText)
            .padding(.horizontal, 16)
            .frame(minHeight: 52)
            .background(theme.selectorSurface, in: Capsule())
        }
        .accessibilityLabel("Who can see it")
        .accessibilityValue(Text(draft.visibility.title))
        .accessibilityHint(Text(draft.visibility.explanation))
        .accessibilityIdentifier("post.audience")
        .disabled(pendingVideoPostID != nil || social.isPosting)
    }

    private var shareButton: some View {
        Button(action: post) {
            Label(pendingVideoPostID == nil ? "Share" : "Retry video", systemImage: pendingVideoPostID == nil ? "arrow.up" : "arrow.clockwise")
                .font(.community(.headline, weight: .bold))
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity, minHeight: 52)
                .foregroundStyle(theme.onPrimaryAction)
                .background(theme.primaryActionSurface, in: Capsule())
                .opacity(canPost || isPreview ? 1 : 0.45)
        }
        .buttonStyle(.plain)
        .disabled(!canPost && !isPreview)
        .allowsHitTesting(!isPreview)
        .accessibilityIdentifier("post.share")
    }

    private func chooseAttachment() {
        editing = nil
        if let lockedSource {
            pickingSource = lockedSource
        } else {
            choosingSource = true
        }
    }

    private func attach(_ item: PostCandidate) {
        draft.attach(item)
        social.clearError()
    }

    private var attachmentRow: some View {
        HStack(spacing: 4) {
            Button(action: chooseAttachment) {
                HStack(spacing: 12) {
                    Image(systemName: attachmentSymbol)
                        .foregroundStyle(theme.accent)
                        .frame(width: 36, height: 36)
                        .background(theme.accent.opacity(0.12), in: Circle())
                    VStack(alignment: .leading, spacing: 3) {
                        if let item = draft.attachment {
                            Text(item.title)
                            if !item.subtitle.isEmpty {
                                Text(item.subtitle)
                                    .font(.community(.caption))
                                    .foregroundStyle(theme.secondaryText)
                            }
                        } else {
                            Text("Attach from your log")
                            Text("Optional")
                                .font(.community(.caption))
                                .foregroundStyle(theme.secondaryText)
                        }
                    }
                    .multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                    if !fixedSubject {
                        Image(systemName: "chevron.forward")
                            .font(.community(.caption, weight: .bold))
                            .foregroundStyle(theme.secondaryText)
                    }
                }
                .frame(minHeight: 48)
                .contentShape(Rectangle())
            }
            .disabled(fixedSubject)
            .accessibilityIdentifier("post.attachment")
            if !fixedSubject && draft.attachment != nil {
                Button {
                    draft.attach(nil)
                    social.clearError()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(theme.secondaryText)
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("Remove attachment")
            }
        }
        .buttonStyle(.plain)
        .font(.community(.subheadline, weight: .semibold))
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(theme.border) }
    }

    private var attachmentSymbol: String {
        switch draft.attachment?.kind {
        case .workout: PostSource.workout.symbol
        case .meal: PostSource.meal.symbol
        case .planner: PostSource.planner.symbol
        default: "link"
        }
    }

    private func instructionsSection(timeOfDay: HomeTimeOfDay) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            EditorialSectionTitle(
                title: "Cooking instructions",
                detail: "Optional. Shown when somebody opens the post."
            )

            TextField(
                "How you made it",
                text: $draft.cookingInstructions,
                axis: .vertical
            )
            .lineLimit(3...12)
            .focused($editing, equals: .instructions)
            .font(.community(.body))
            .foregroundStyle(timeOfDay.canvasPrimaryText)
            .textInputAutocapitalization(.sentences)
            .padding(.vertical, 12)
            .overlay(alignment: .bottom) {
                Divider()
            }
            .onChange(of: draft.cookingInstructions) { _, value in
                if value.count > Self.instructionsLimit {
                    draft.cookingInstructions = String(value.prefix(Self.instructionsLimit))
                }
            }

            Text("\(draft.cookingInstructions.count)/\(Self.instructionsLimit)")
                .font(.community(.caption2).monospacedDigit())
                .foregroundStyle(timeOfDay.canvasSecondaryText)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    // MARK: - Visibility

    /// Whether the load goes out with the workout.
    ///
    /// Separate from who can see the post, because it is a different question:
    /// this one is about how much of what you did is shown, not about who is
    /// shown it. Turning it off withholds the weights and the volume; the
    /// exercises, sets and reps still go — "4 × 8" is what was done, and it is
    /// the load people are shy about, not the count.
    private func weightsSection(timeOfDay: HomeTimeOfDay) -> some View {
        VStack(alignment: .leading, spacing: 13) {
            EditorialSectionTitle(title: "What to show")

            EditorialRuleGroup {
                Toggle(isOn: $draft.showsWeights) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Show the weights I lifted")
                            .font(.community(.subheadline, weight: .semibold))
                            .foregroundStyle(timeOfDay.primaryText)
                        Text(
                            draft.showsWeights
                                ? "Your top set and total volume go out with the workout."
                                : "Exercises, sets and reps still go out. The load does not."
                        )
                        .font(.community(.caption))
                        .foregroundStyle(timeOfDay.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .tint(timeOfDay.accent)
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }
        }
    }

    private func notice(
        _ message: String,
        timeOfDay: HomeTimeOfDay,
        retry: (() -> Void)? = nil
    ) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(timeOfDay.accent)
            VStack(alignment: .leading, spacing: 6) {
                Text(message)
                    .fixedSize(horizontal: false, vertical: true)
                if let retry {
                    Button("Try again", action: retry)
                        .font(.community(.caption).weight(.semibold))
                        .foregroundStyle(timeOfDay.accent)
                        .disabled(social.isPosting)
                }
            }
            Spacer(minLength: 0)
        }
        .font(.community(.caption))
        .foregroundStyle(timeOfDay.canvasSecondaryText)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            timeOfDay.accent.opacity(0.09),
            in: RoundedRectangle(cornerRadius: 12)
        )
    }

    private func postingOverlay(timeOfDay: HomeTimeOfDay) -> some View {
        ZStack {
            Color.black.opacity(0.12).ignoresSafeArea()
            ProgressView(postingOverlayTitle)
                .padding(18)
                .foregroundStyle(timeOfDay.primaryText)
                .background(
                    timeOfDay.surfaceRaised,
                    in: RoundedRectangle(cornerRadius: 16)
                )
        }
    }

    // MARK: - Sending

    /// Names what the sheet is for. A page that already knows the kind should
    /// say so at the top rather than leave the user to infer it from the list.
    /// Whole phrases rather than "Share a" plus a noun, which only works in
    /// languages where the article does not depend on the noun.
    private var composerTitle: LocalizedStringKey {
        if fixedSubject { return "Share" }
        switch lockedSource {
        case nil: return "New Post"
        case .workout: return "Share a Workout"
        case .meal: return "Share a Meal"
        case .planner: return "Share a Calendar Entry"
        }
    }

    private var postingOverlayTitle: LocalizedStringKey {
        switch social.postingStep {
        case .uploadingVideo: "Uploading video…"
        case .discarding: "Removing post…"
        case .publishing, nil: "Publishing…"
        }
    }

    // MARK: - Media

    private func chooseMedia(_ filter: PHPickerFilter = .any(of: [.images, .videos])) {
        editing = nil
        mediaFilter = filter
        showingLibrary = true
    }

    private var mediaPreview: some View {
        VStack(spacing: 10) {
            if let videoDraft {
                LocalClipPreview(url: videoDraft.fileURL)
                    .id(videoDraft.fileURL)
                    .frame(height: 268)
                    .clipShape(RoundedRectangle(cornerRadius: 22))
                Text("Video beta: up to 30 seconds, 15 MB, 1080p. Processing continues after upload.")
                    .font(.community(.caption))
                    .foregroundStyle(theme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let photo {
                Image(uiImage: photo.preview)
                    .resizable()
                    .scaledToFit()
                    .frame(maxHeight: videoDraft == nil ? 340 : 136)
                    .clipShape(RoundedRectangle(cornerRadius: 22))
                    .accessibilityLabel("Photo")
            }
            HStack(spacing: 10) {
                if let photo {
                    Button {
                        editing = nil
                        framing = PendingPhoto(image: photo.original)
                    } label: {
                        Label("Reframe", systemImage: "crop")
                            .padding(.horizontal, 16)
                            .frame(minHeight: 44)
                            .background(theme.selectorSurface, in: Capsule())
                    }
                    .accessibilityIdentifier("post.reframe")
                }
                if photo == nil && videoDraft == nil {
                    Button {
                        chooseMedia()
                    } label: {
                        Label("Add photo or video", systemImage: "photo.on.rectangle")
                            .frame(maxWidth: .infinity, minHeight: 56)
                            .background(theme.selectorSurface, in: RoundedRectangle(cornerRadius: 18))
                    }
                    if UIImagePickerController.isSourceTypeAvailable(.camera) {
                        Button {
                            editing = nil
                            Task { await openCamera() }
                        } label: {
                            Image(systemName: "camera")
                                .frame(width: 56, height: 56)
                                .background(theme.selectorSurface, in: Circle())
                        }
                        .accessibilityLabel("Open camera")
                        .disabled(isOpeningCamera)
                    }
                } else {
                    Spacer(minLength: 0)
                    Menu {
                        if photo == nil {
                            Button("Add a photo", systemImage: "photo") { chooseMedia(.images) }
                        }
                        if videoDraft == nil {
                            Button("Add a video", systemImage: "video") { chooseMedia(.videos) }
                        } else {
                            Button("Replace video", systemImage: "arrow.triangle.2.circlepath") {
                                chooseMedia(.videos)
                            }
                            Button("Remove video", systemImage: "trash", role: .destructive) {
                                replaceVideo(with: nil)
                            }
                        }
                        if photo != nil {
                            Button("Replace photo", systemImage: "arrow.triangle.2.circlepath") {
                                chooseMedia(.images)
                            }
                            Button("Remove photo", systemImage: "trash", role: .destructive) {
                                photo = nil
                                clearMediaError()
                            }
                        }
                    } label: {
                        Label("Edit", systemImage: "ellipsis.circle")
                            .padding(.horizontal, 16)
                            .frame(minHeight: 44)
                            .background(theme.selectorSurface, in: Capsule())
                    }
                }
            }
            .buttonStyle(.plain)
            .font(.community(.subheadline, weight: .semibold))
            .foregroundStyle(theme.primaryText)

            if let cameraMessage, photo == nil, videoDraft == nil {
                Text(cameraMessage)
                    .font(.community(.caption))
                    .foregroundStyle(theme.secondaryText)
                Button("Camera & microphone settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
            }
        }
    }

    @ViewBuilder private var feedback: some View {
        if let importing {
            ProgressView(importing == .photo ? "Loading photo…" : "Checking video…")
                .font(.community(.footnote))
                .frame(maxWidth: .infinity, minHeight: 44)
        } else if let importError {
            HStack {
                Text(importError)
                    .font(.community(.footnote))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button {
                    self.importError = nil
                } label: {
                    Image(systemName: "xmark.circle.fill").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Dismiss")
            }
        } else if !social.isConnected && !isPreview {
            notice(String(localized: "Connect to Rytivo to post.", bundle: .app, locale: .app), timeOfDay: theme)
        } else if let message = social.errorMessage {
            notice(message, timeOfDay: theme, retry: retryAfterFailure)
        }
    }

    private func retryControls(postID: Int) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(
                pendingVideoPostIsEmpty
                    ? "Your post is saved, but only you can see it until its video is added. Retry attaches the video to that same post."
                    : "Your post is saved. Retry attaches the video to that same post."
            )
            .font(.community(.caption))
            .foregroundStyle(theme.secondaryText)
            HStack {
                Button("Replace video") { chooseMedia(.videos) }
                Spacer()
                if pendingVideoPostIsEmpty {
                    Button("Discard post", role: .destructive) {
                        Task {
                            if await social.discard(postID: postID) { dismiss() }
                        }
                    }
                }
            }
            .font(.community(.subheadline, weight: .semibold))
            .frame(minHeight: 44)
        }
        .disabled(social.isPosting || importing != nil)
    }

    // One import owns the preview. A cancelled or failed replacement keeps
    // the last successful photo/clip and never abandons a new temporary file.
    private func importVideo(item: PhotosPickerItem? = nil, captured: PostVideoDraft? = nil) {
        importTask?.cancel()
        importing = .video
        clearMediaError()
        importTask = Task {
            var imported = captured
            defer { if !Task.isCancelled { importing = nil } }
            do {
                if let item {
                    imported = try await item.loadTransferable(type: PostVideoDraft.self)
                }
                guard let imported else { throw VideoBetaLimits.ValidationError.format }
                try await imported.validate()
                try Task.checkCancellation()
                replaceVideo(with: imported)
            } catch {
                imported?.discard()
                if !Task.isCancelled { importError = error.localizedDescription }
            }
        }
    }

    private func replaceVideo(with clip: PostVideoDraft?) {
        videoDraft?.discard()
        videoDraft = clip
        clearMediaError()
    }

    private func clearMediaError() {
        importError = nil
        cameraMessage = nil
        social.clearError()
    }

    private func importPhoto(item: PhotosPickerItem? = nil, captured: UIImage? = nil) {
        importTask?.cancel()
        importing = .photo
        clearMediaError()
        importTask = Task {
            defer { if !Task.isCancelled { importing = nil } }
            do {
                var loaded = captured
                if let item, let data = try await item.loadTransferable(type: Data.self) {
                    // Bound memory even for a high-resolution library original.
                    loaded = await PhotoDecoding.downsample(data, maxPixel: 4096)
                }
                guard !Task.isCancelled else { return }
                guard let image = loaded else { importError = unreadablePhoto; return }
                let ratio = PostPhotoRatio.clamped(image.size)
                let encoded = await Self.preparePhoto(image, ratio: ratio)
                guard !Task.isCancelled else { return }
                guard let jpeg = encoded else {
                    framing = PendingPhoto(image: image)
                    return
                }
                setPhoto(original: image, jpeg: jpeg)
            } catch {
                if !Task.isCancelled { importError = error.localizedDescription }
            }
        }
    }

    /// Match the cropper's initial "Original" window without making the
    /// creator confirm it. Reframe still opens the full source image.
    @concurrent
    private nonisolated static func preparePhoto(_ image: UIImage, ratio: CGFloat) async -> Data? {
        let upright = PhotoCropperView.uprightCopy(of: image)
        guard let source = upright.cgImage else { return nil }
        let width = min(upright.size.width, upright.size.height * ratio)
        let height = width / ratio
        let crop = CGRect(x: (upright.size.width - width) / 2, y: (upright.size.height - height) / 2,
                          width: width, height: height).integral
        guard let cut = source.cropping(to: crop) else { return nil }
        return PhotoCropperView.encodedJPEG(cut, longestEdge: 2048)
    }

    private var unreadablePhoto: String {
        String(localized: "That photo could not be read.", bundle: .app, locale: .app)
    }

    private func setPhoto(original: UIImage, jpeg: Data) {
        guard jpeg.count <= 5 * 1024 * 1024 else {
            importError = String(localized: "That photo is still larger than 5 MB once framed.", bundle: .app, locale: .app)
            return
        }
        guard let preview = UIImage(data: jpeg) else { importError = unreadablePhoto; return }
        clearMediaError()
        photo = DraftPhoto(original: original, preview: preview, jpeg: jpeg)
    }

    @MainActor private func openCamera() async {
        guard !isOpeningCamera else { return }
        isOpeningCamera = true
        defer { isOpeningCamera = false }
        guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
            cameraMessage = String(localized: "Camera capture is unavailable here. Choose a photo or video from your camera roll.", bundle: .app, locale: .app)
            return
        }
        guard AVCaptureDevice.authorizationStatus(for: .video) != .restricted else {
            cameraMessage = String(localized: "Camera access is restricted on this device. You can still choose from your camera roll.", bundle: .app, locale: .app)
            return
        }
        let cameraAllowed = await AVCaptureDevice.requestAccess(for: .video)
        guard !Task.isCancelled else { return }
        guard cameraAllowed else {
            cameraMessage = String(localized: "Allow camera access in Settings, or choose from your camera roll.", bundle: .app, locale: .app)
            return
        }
        cameraAllowsVideo = await AVCaptureDevice.requestAccess(for: .audio)
        guard !Task.isCancelled else { return }
        cameraMessage = cameraAllowsVideo
            ? nil
            : String(localized: "Microphone access is off. You can still take a photo or choose a video from your camera roll.", bundle: .app, locale: .app)
        showingCamera = true
    }

    @MainActor private func finishCamera() {
        guard let result = cameraResult else { return }
        cameraResult = nil
        switch result {
        case .library:
            chooseMedia()
        case .cancelled:
            break
        case .failure(let message):
            cameraMessage = message
        case .photo(let image):
            importPhoto(captured: image)
        case .video(let clip):
            importVideo(captured: clip)
        }
    }

    private var retryAfterFailure: (() -> Void)? {
        guard canPost, social.errorIsRetryable, pendingVideoPostID == nil else { return nil }
        return { post() }
    }

    private func post() {
        guard canPost, let submission else { return }
        editing = nil
        Task {
            guard canPost else { return }
            if let pendingVideoPostID, let videoDraft {
                if await social.retryVideo(postID: pendingVideoPostID, draft: videoDraft) { dismiss() }
                return
            }
            let sent = await social.post(
                kind: submission.kind,
                sourceID: submission.sourceID,
                caption: submission.caption,
                visibility: submission.visibility,
                showsWeights: submission.showsWeights,
                photo: photo.map { PostPhoto(contentType: "image/jpeg", base64: $0.jpeg.base64EncodedString()) },
                cookingInstructions: submission.cookingInstructions,
                video: videoDraft,
                takeOf: takeOf?.id
            )
            if sent { dismiss() }
            else if videoDraft != nil, let saved = social.lastPosted {
                pendingVideoPostID = saved.id
                pendingVideoPostIsEmpty = saved.kind == .media && saved.imageURL == nil
            }
        }
    }

#if DEBUG
    @State private var didLoadPreview = false

    private func loadPreviewIfNeeded() {
        guard !didLoadPreview else { return }
        didLoadPreview = true
        let environment = ProcessInfo.processInfo.environment
        if environment["REPBASE_COMPOSER_CROP"] != nil {
            framing = PendingPhoto(image: PhotoCropperPreview.sample)
        } else if environment["REPBASE_SOCIAL_PREVIEW"] == "compose-photo" {
            if let photo = UIImage(named: "TrainingCardio") {
                importPhoto(captured: photo)
            }
        } else if environment["REPBASE_SOCIAL_PREVIEW"] == "compose-video" {
            draft.visibility = .followers
            draft.caption = "First clip of the day."
            if let clip = try? PostVideoDraft.copyFrom(URL.documentsDirectory.appendingPathComponent("preview.mp4")) {
                importVideo(captured: clip)
            }
        }
    }
#endif
}

/// Preview the local file without waiting for a server poster or auto-playing audio.
private struct LocalClipPreview: View {
    let url: URL
    @State private var player: AVPlayer?
    @State private var poster: UIImage?

    var body: some View {
        ZStack {
            Color.black
            if let player {
                VideoPlayer(player: player)
            } else {
                Button {
                    let clip = AVPlayer(url: url)
                    player = clip
                    clip.play()
                } label: {
                    ZStack {
                        if let poster {
                            Image(uiImage: poster)
                                .resizable()
                                .scaledToFit()
                        }
                        Image(systemName: "play.fill")
                            .font(.system(size: 24, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 64, height: 64)
                            .background(.black.opacity(0.58), in: Circle())
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Play video")
            }
        }
        .task(id: url) {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.maximumSize = CGSize(width: 960, height: 960)
            generator.appliesPreferredTrackTransform = true
            if let frame = try? await generator.image(at: .zero), !Task.isCancelled {
                poster = UIImage(cgImage: frame.image)
            }
        }
        .onDisappear {
            player?.pause()
            player = nil
        }
    }
}
