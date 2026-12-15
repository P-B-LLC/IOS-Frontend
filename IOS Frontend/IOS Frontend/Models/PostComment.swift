//
//  PostComment.swift
//  IOS Frontend
//
//  What people said under a post.
//
//  One level of nesting, enforced by the server: a thread is a comment and the
//  replies under it. Deeper than that indents off the side of a phone and stops
//  being readable, so a reply to a reply is refused rather than re-parented.
//

import Foundation

nonisolated struct PostComment: Identifiable, Equatable, Hashable, Sendable {
    let id: Int
    let postID: Int
    var author: PostAuthor
    /// Nil for a top-level comment.
    var parentID: Int?
    var body: String
    /// Always empty on a reply, because a reply cannot have any.
    var replies: [PostComment]
    /// Whether the person reading wrote it, and so may delete it.
    var viewerIsAuthor: Bool
    var createdAt: Date

    var isReply: Bool { parentID != nil }

    /// This comment and its replies, counted the way the post's badge counts
    /// them — the server includes replies in `commentCount`.
    var totalCount: Int { 1 + replies.count }
}

/// A comment being written, and where it is going.
nonisolated struct CommentDraft: Equatable, Hashable, Sendable {
    var body: String = ""
    /// The comment being answered, or nil to start a new thread.
    var replyingTo: PostComment?

    var isSendable: Bool {
        !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// What the composer says it is about to do.
    var placeholder: String {
        guard let replyingTo else { return String(localized: "Add a comment", bundle: .app, locale: .app) }
        return String(localized: "Reply to \(replyingTo.author.displayName)", bundle: .app, locale: .app)
    }

    mutating func clear() {
        body = ""
        replyingTo = nil
    }
}

nonisolated struct ChatBatch<Item: Sendable>: Sendable {
    let items: [Item]
    let hasMore: Bool
}

nonisolated struct ChatConversation: Identifiable, Sendable {
    let peer: PostAuthor
    let latest: ChatMessage
    let unread: Bool
    var id: Int { peer.id }
}

nonisolated struct ChatMessage: Identifiable, Equatable, Sendable {
    let id: Int
    let senderID: Int
    let body: String
    let createdAt: Date
}

/// Keep the incremental read cursor separate from messages returned by
/// sends. A reply may arrive between the previous read and a send response.
nonisolated struct ChatTimeline: Sendable {
    private(set) var messages: [ChatMessage] = []
    private(set) var newestReadID: Int?
    private(set) var hasOlder = false

    mutating func receive(_ batch: ChatBatch<ChatMessage>, older: Bool) {
        if older || newestReadID == nil { hasOlder = batch.hasMore }
        if !older, let latest = batch.items.map(\.id).max() {
            newestReadID = max(newestReadID ?? 0, latest)
        }
        merge(batch.items)
    }

    mutating func merge(_ incoming: [ChatMessage]) {
        guard !incoming.isEmpty else { return }
        var known = Set(messages.map(\.id))
        messages.append(contentsOf: incoming.filter { known.insert($0.id).inserted })
        messages.sort { $0.id < $1.id }
    }
}
