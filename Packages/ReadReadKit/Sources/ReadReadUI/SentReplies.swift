import Foundation

/// A reply the reader has just sent, as the instance answered with it.
struct SentReply: Identifiable, Sendable {

    /// The account it was sent as, whose instance the ids in ``status`` belong to.
    var accountID: UUID

    var status: RenderableStatus

    /// Both halves, because a status id alone only names a post on its own instance.
    var id: String { "\(accountID.uuidString):\(status.id)" }
}

/// The replies sent since the app was launched, by the post each one answers.
///
/// The reading pane shows them directly below that post. Loading the conversation again after
/// sending would not do instead: the pane only loads it on opening a post, and only where the
/// reader wants that, and an instance needs a moment to include a new reply — longer still when it
/// was sent from another account and has to travel between two servers.
///
/// Not stored. The instance has the reply, so by the next launch the conversation itself does too.
struct SentReplies: Sendable {

    private var byItem: [String: [SentReply]] = [:]

    /// Adds a reply to the post it answers, unless it is already there.
    ///
    /// Sending the same draft again after a timeout is answered with the post the first attempt
    /// created, which must not be shown twice.
    mutating func record(_ reply: SentReply, to itemID: String) {
        guard byItem[itemID]?.contains(where: { $0.id == reply.id }) != true else { return }
        byItem[itemID, default: []].append(reply)
    }

    /// Forgets a reply the reader has deleted, by its address.
    mutating func remove(url: URL) {
        byItem = byItem.mapValues { $0.filter { $0.status.url != url } }
    }

    /// The replies to a post that its loaded conversation does not include, oldest first.
    ///
    /// Once the conversation has a reply, that copy is the one to show: it is fresher and stands in
    /// its place among the others.
    ///
    /// - Parameters:
    ///   - loaded: The posts below the one being read, or nothing while there is no conversation.
    ///   - accountID: The account `loaded` was fetched through. A reply sent as another account has
    ///     a different id there, so it is recognized by its address, which every instance agrees on.
    func replies(
        to itemID: String,
        missingFrom loaded: [RenderableStatus],
        loadedThrough accountID: UUID?
    ) -> [SentReply] {
        (byItem[itemID] ?? []).filter { reply in
            !loaded.contains { post in
                (reply.accountID == accountID && post.id == reply.status.id)
                    || (post.url != nil && post.url == reply.status.url)
            }
        }
    }
}
