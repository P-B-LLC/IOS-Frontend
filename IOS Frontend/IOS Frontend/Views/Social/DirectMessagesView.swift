import SwiftUI

/// Keep message bodies in the presented view only. Reconnecting creates a
/// new view identity and discards the old session's drafts and responses.
struct DirectInboxView: View {
    @Environment(SocialStore.self) private var social

    var body: some View {
        ConversationList()
            .id(social.chatSession)
            .navigationTitle("Messages")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.visible, for: .navigationBar)
    }
}

private struct ConversationList: View {
    @Environment(SocialStore.self) private var social
    @Environment(SocialProfileStore.self) private var profile
    @Environment(\.scenePhase) private var phase
    @State private var rows: [ChatConversation] = []
    @State private var hasMore = false
    @State private var loading = false
    @State private var errorMessage: String?
    @State private var search = ""
    @State private var composing = false
    @State private var visible = false

    private var contacts: [PostAuthor] {
        guard let id = profile.viewerID else { return [] }
        let followers = Set((social.followersByUser[id] ?? []).map(\.id))
        return (social.followingByUser[id] ?? []).filter {
            followers.contains($0.id) && !social.isBlockedForChat($0.id)
                && (search.isEmpty || $0.username.localizedCaseInsensitiveContains(search)
                    || $0.displayName.localizedCaseInsensitiveContains(search))
        }
    }

    var body: some View {
        List {
            if composing || !search.isEmpty || (rows.isEmpty && !loading) {
                Section {
                    ForEach(contacts, id: \.id) { peer in
                        NavigationLink {
                            DirectThreadView(peer: peer)
                        } label: {
                            Label(peer.displayName, systemImage: "person.crop.circle")
                        }
                    }
                } header: {
                    Text("New message")
                } footer: {
                    Text("You can message people who follow you back.")
                }
            }
            if search.isEmpty && !composing {
                ForEach(rows.filter { !social.isBlockedForChat($0.id) }) { row in
                    NavigationLink {
                        DirectThreadView(peer: row.peer)
                    } label: { conversation(row) }
                }
                if hasMore && !loading {
                    Button("Load more") { Task { await load(older: true) } }
                }
            }
            if loading { ProgressView().frame(maxWidth: .infinity) }
            if let errorMessage {
                Text(errorMessage).foregroundStyle(.secondary)
                Button("Retry") { Task { await load() } }
            }
        }
        .listStyle(.plain)
        .searchable(text: $search, prompt: "Search")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    composing.toggle()
                    search = ""
                } label: { Image(systemName: composing ? "xmark" : "square.and.pencil") }
                .accessibilityLabel(composing ? "Done" : "New message")
            }
        }
        .refreshable { await load() }
        .onAppear { visible = true }
        .onDisappear { visible = false }
        .task(id: visible && phase == .active && social.isConnected) {
            guard visible, phase == .active, social.isConnected else { return }
            if let viewer = profile.viewerID, social.followingByUser[viewer] == nil || social.followersByUser[viewer] == nil {
                await social.loadRelationships(for: viewer)
            }
            await load()
        }
    }

    private func conversation(_ row: ChatConversation) -> some View {
        HStack(spacing: 12) {
            Text(row.peer.initials)
                .font(.community(.headline, weight: .bold))
                .frame(width: 48, height: 48)
                .background(HomeTimeOfDay.current.accent.opacity(0.16), in: Circle())
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(row.peer.username).font(.community(.headline)).lineLimit(1)
                    Spacer()
                    Text(row.latest.createdAt, style: .relative).font(.caption).foregroundStyle(.secondary)
                }
                Text(row.latest.body).font(.community(.subheadline, weight: row.unread ? .bold : .regular))
                    .foregroundStyle(row.unread ? Color.primary : Color.secondary)
                    .lineLimit(1)
            }
            if row.unread {
                Circle().fill(HomeTimeOfDay.current.accent).frame(width: 9, height: 9)
                    .accessibilityLabel("Unread")
            }
        }
        .padding(.vertical, 6)
    }

    private func load(older: Bool = false) async {
        guard let repo = social.chatRepository, !loading else { return }
        let session = social.chatSession
        loading = true
        defer { loading = false }
        do {
            let page = try await repo.inbox(before: older ? rows.last?.latest.id : nil)
            guard session == social.chatSession else { return }
            if !older { rows.removeAll() }
            let existing = Set(rows.map(\.id))
            rows.append(contentsOf: page.items.filter { !existing.contains($0.id) })
            hasMore = page.hasMore
            errorMessage = nil
        } catch { errorMessage = chatFailure(error) }
    }
}

struct DirectThreadView: View {
    let peer: PostAuthor
    @Environment(SocialStore.self) private var social

    var body: some View {
        PrivateConversation(peer: peer)
            .id(social.chatSession)
            .navigationTitle(peer.username)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.visible, for: .navigationBar)
    }
}

private func chatFailure(_ error: Error) -> String? {
    if case APIServiceError.undocumentedStatus(404) = error {
        return String(localized: "This conversation is unavailable.", bundle: .app, locale: .app)
    }
    return error.userFacingMessage
}

private struct PrivateConversation: View {
    let peer: PostAuthor
    @Environment(SocialStore.self) private var social
    @Environment(\.scenePhase) private var phase
    @Environment(\.dismiss) private var dismiss
    @State private var timeline = ChatTimeline()
    @State private var draft = ""
    @State private var retryKey = UUID()
    @State private var retryBody: String?
    @State private var sending = false
    @State private var loading = false
    @State private var ready = false
    @State private var visible = false
    @State private var atBottom = true
    @State private var lastReceipt: Int?
    @State private var errorMessage: String?
    @State private var failedAction: String?
    @State private var reporting: ChatMessage?
    @State private var reported = false
    @State private var blocking = false
    @State private var scrollToEnd = 0
    @State private var revision = UUID()

    private var text: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var active: Bool { visible && phase == .active && social.isConnected && !social.isBlockedForChat(peer.id) }

    var body: some View {
        VStack(spacing: 0) {
            if social.isBlockedForChat(peer.id) {
                Text("This conversation is unavailable.")
            } else {
                history
                if let message = failedAction ?? errorMessage {
                    HStack {
                        Text(message).font(.footnote)
                        if errorMessage != nil {
                            Button("Retry") { Task { await load() } }
                        }
                    }
                    .padding(10)
                }
                composer
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button("Block user", role: .destructive) { blocking = true }
                } label: { Image(systemName: "ellipsis.circle") }
                .accessibilityLabel("Block user")
            }
        }
        .confirmationDialog("Block \(peer.displayName)", isPresented: $blocking, titleVisibility: .visible) {
            Button("Block user", role: .destructive) {
                Task {
                    await social.block(peer)
                    if social.isBlockedForChat(peer.id) { dismiss() }
                    else { failedAction = social.errorMessage }
                }
            }
        }
        .confirmationDialog("Report message", isPresented: Binding(
            get: { reporting != nil }, set: { if !$0 { reporting = nil } }
        ), titleVisibility: .visible, presenting: reporting) { message in
            Button("Report", role: .destructive) { Task { await report(message) } }
        }
        .alert("Report sent", isPresented: $reported) { Button("Done", role: .cancel) {} }
        .onAppear { visible = true }
        .onDisappear { visible = false }
        .task(id: active) {
            guard active else { return }
            // Only one visible conversation polls. Reads after the last ID
            // never download previous pages or write a receipt for each poll.
            while !Task.isCancelled && active {
                await load()
                do {
                    try await Task.sleep(for: .seconds(errorMessage == nil ? 10 : 45))
                } catch { break }
            }
        }
    }

    private var history: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 9) {
                    if loading && timeline.messages.isEmpty { ProgressView() }
                    if timeline.hasOlder {
                        Button("Load more") { Task { await load(older: true) } }
                            .disabled(loading)
                    }
                    if ready && timeline.messages.isEmpty {
                        Text("You can message people who follow you back.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    ForEach(timeline.messages) { message in bubble(message) }
                    Color.clear.frame(height: 1).id("end")
                        .onScrollVisibilityChange { showing in
                            atBottom = showing
                            if showing { Task { await markRead() } }
                        }
                }
                .padding(.horizontal, 16).padding(.top, 16)
            }
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .scrollDismissesKeyboard(.interactively)
            .refreshable { await load() }
            .onChange(of: scrollToEnd) { proxy.scrollTo("end", anchor: .bottom) }
        }
    }

    private func bubble(_ message: ChatMessage) -> some View {
        let incoming = message.senderID == peer.id
        let theme = HomeTimeOfDay.current
        return HStack(alignment: .bottom, spacing: 6) {
            if !incoming { Spacer(minLength: 52) }
            VStack(alignment: incoming ? .leading : .trailing, spacing: 3) {
                Text(verbatim: message.body)
                    .font(.community(.body))
                    .foregroundStyle(incoming ? theme.primaryText : theme.onPrimaryAction)
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(incoming ? theme.surfaceRaised : theme.primaryActionSurface,
                                in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .textSelection(.enabled)
                Text(message.createdAt, format: .dateTime.month(.abbreviated).day().hour().minute().locale(.app))
                    .font(.caption2).foregroundStyle(.secondary)
            }
            if incoming {
                Button { reporting = message } label: {
                    Image(systemName: "ellipsis").frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .foregroundStyle(.secondary)
                .accessibilityLabel("Report message")
                Spacer(minLength: 8)
            }
        }
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 6) {
            TextField("Message", text: $draft, axis: .vertical)
                .lineLimit(1...5)
                .padding(.vertical, 11).padding(.horizontal, 16)
                .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 24))
                .disabled(!ready || sending)
                .onChange(of: draft) {
                    if draft.unicodeScalars.count > 1000 { draft = String(draft.unicodeScalars.prefix(1000)) }
                }
            Button { Task { await send() } } label: {
                Group {
                    if sending { ProgressView() }
                    else { Image(systemName: "arrow.up.circle.fill").font(.system(size: 35)) }
                }
                .frame(width: 44, height: 44)
            }
            .accessibilityLabel("Send message")
            .disabled(!ready || sending || text.isEmpty)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    private func load(older: Bool = false) async {
        guard let repo = social.chatRepository, !loading, active else { return }
        let session = social.chatSession
        loading = true
        defer { loading = false }
        do {
            let readRevision = revision
            var cursor = older ? nil : timeline.newestReadID
            repeat {
                let page = try await repo.history(peer: peer.id, before: older ? timeline.messages.first?.id : nil,
                                                  after: cursor)
                guard active, session == social.chatSession, revision == readRevision, !Task.isCancelled else { return }
                let follow = !ready || atBottom
                timeline.receive(page, older: older)
                ready = true
                errorMessage = nil
                if !older, follow, !page.items.isEmpty { scrollToEnd += 1 }
                // History reads go backwards one page on demand. Incremental
                // reads return the oldest unseen messages first.
                guard !older, page.hasMore, let previous = cursor,
                      let next = timeline.newestReadID, next > previous else { break }
                cursor = next
            } while !Task.isCancelled
            if !older, atBottom { await markRead() }
        } catch {
            guard session == social.chatSession else { return }
            if case APIServiceError.undocumentedStatus(404) = error {
                revision = UUID()
                timeline = ChatTimeline()
                ready = false
            }
            errorMessage = chatFailure(error)
        }
    }

    private func markRead() async {
        guard active, let repo = social.chatRepository,
              let last = timeline.messages.last(where: { $0.senderID == peer.id })?.id,
              last > (lastReceipt ?? 0) else { return }
        lastReceipt = last
        do { try await repo.readMessages(peer: peer.id, through: last) }
        catch { if lastReceipt == last { lastReceipt = nil } }
    }

    private func send() async {
        guard active, ready, let repo = social.chatRepository, !sending, !text.isEmpty else { return }
        let session = social.chatSession
        let body = text
        if retryBody != body { retryBody = body; retryKey = UUID() }
        sending = true
        defer { sending = false }
        do {
            let response = try await repo.sendMessage(peer: peer.id, text: body, key: retryKey)
            guard session == social.chatSession else { return }
            timeline.merge([response])
            draft = ""
            failedAction = nil
            retryBody = nil
            scrollToEnd += 1
        } catch {
            guard session == social.chatSession else { return }
            failedAction = chatFailure(error)
            if case APIServiceError.undocumentedStatus(404) = error {
                revision = UUID()
                timeline = ChatTimeline()
                ready = false
                errorMessage = failedAction
                failedAction = nil
            }
        }
    }

    private func report(_ message: ChatMessage) async {
        guard let repo = social.chatRepository, message.senderID == peer.id else { return }
        do {
            try await repo.reportMessage(id: message.id)
            reported = true
            failedAction = nil
        } catch { failedAction = chatFailure(error) }
    }
}
