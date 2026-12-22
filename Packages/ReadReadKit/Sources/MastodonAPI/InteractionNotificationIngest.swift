import Foundation
import ReadReadModel
import ReadReadSupport
import SwiftData

/// Fetches who liked and boosted the reader's posts, and stores it as ``InteractionNotification``
/// rows.
///
/// A walk of its own rather than another stream through ``MastodonIngestPlanner``: that planner
/// writes posts into the timeline, and a like is not a post. What it shares with the mentions walk
/// is the stop line — the newest notification id a completed run saw, kept in a ``SyncCursor`` —
/// so a refresh asks for one short page when nothing has happened.
///
/// ## The first run
///
/// The first run fetches a single page and stores it **already seen**. Everything on it happened
/// before the app was looking, and counting it would greet the reader with a badge of forty for
/// likes they saw in another client long ago. Only what arrives after that counts.
///
/// ## A run cut short
///
/// A run that runs out of time stores nothing and leaves the stop line where it was, so the next
/// one starts again from the top — a stop line raised past pages never fetched would skip them for
/// good. A run that reaches its page limit is different: it has everything newest-first up to that
/// limit, and what lies past it is older than anyone will scroll back for.
@ModelActor
public actor InteractionNotificationIngest {

    /// The cursor stream these notifications are remembered under.
    public static let streamKey = "interactions"

    /// How many pages a run may fetch once the first run is behind it.
    ///
    /// Five pages of forty is two hundred likes and boosts since the last refresh, which a personal
    /// account does not reach between two refreshes. Bounded all the same, because each page is a
    /// request and a viral post must not turn one refresh into dozens.
    public static let maxPages = 5

    /// Fetches what is new since the last completed run and stores it.
    ///
    /// - Returns: How many notifications were stored.
    @discardableResult
    public func ingest(
        accountID: UUID,
        client: MastodonClient,
        pageSize: Int = MastodonClient.maxTimelineLimit,
        maxPages: Int = maxPages,
        hasTimeRemaining: @escaping @Sendable () -> Bool = { true }
    ) async throws -> Int {
        let cursor = try cursor(for: accountID)
        let isFirstRun = cursor.lastCompletedRunAt == nil
        let stopLine = cursor.highestSeenID.isEmpty ? nil : MastodonStatusID(cursor.highestSeenID)
        let pageLimit = isFirstRun ? 1 : max(1, maxPages)

        var collected: [MastodonNotification] = []
        var newest = stopLine
        var maxID: String?
        var pages = 0

        walk: while pages < pageLimit {
            guard hasTimeRemaining() else {
                // Nothing stored, and the stop line stays put. See the type's own notes.
                return 0
            }
            try Task.checkCancellation()

            let page = try await client.interactionNotifications(limit: pageSize, maxID: maxID)
            pages += 1

            for notification in page.notifications {
                if let stopLine, notification.id <= stopLine {
                    break walk
                }
                if newest == nil || notification.id > newest! {
                    newest = notification.id
                }
                collected.append(notification)
            }

            guard let next = page.nextMaxID, !page.notifications.isEmpty else { break }
            maxID = next
        }

        let stored = try store(collected, accountID: accountID, asSeen: isFirstRun)
        cursor.highestSeenID = newest?.rawValue ?? ""
        cursor.lastCompletedRunAt = .now
        try modelContext.save()

        // After the save, not before it: a fetch offset is applied to the saved rows only, and the
        // rows still waiting to be inserted come back on top of the result — so pruning first
        // deleted everything this run had just fetched.
        try InteractionNotifications.prune(accountID: accountID, in: modelContext)
        if modelContext.hasChanges {
            try modelContext.save()
        }
        return stored
    }

    /// Writes the likes and boosts among `notifications`, skipping any already stored.
    private func store(
        _ notifications: [MastodonNotification],
        accountID: UUID,
        asSeen: Bool
    ) throws -> Int {
        let ids = notifications.map {
            InteractionNotification.id(accountID: accountID, notificationID: $0.id.rawValue)
        }
        let existing = Set(try modelContext.fetch(FetchDescriptor<InteractionNotification>(
            predicate: #Predicate { ids.contains($0.id) }
        )).map(\.id))

        var stored = 0
        for notification in notifications {
            guard let row = Self.row(for: notification, accountID: accountID, isUnseen: !asSeen),
                  !existing.contains(row.id)
            else { continue }
            modelContext.insert(row)
            stored += 1
        }
        return stored
    }

    /// Maps a notification onto the store's shape, or nil for anything but a like or a boost of a
    /// post that is still there.
    ///
    /// The type is checked here as well as asked for, because an instance older than `types[]`
    /// answers with every kind.
    static func row(
        for notification: MastodonNotification,
        accountID: UUID,
        isUnseen: Bool
    ) -> InteractionNotification? {
        guard let kind = InteractionNotification.Kind(rawValue: notification.type),
              let account = notification.account,
              let status = notification.status
        else { return nil }

        // The reader's own post, never a boost of someone else's: nobody is notified that their
        // boost was liked. `displayStatus` all the same, so that if an instance ever does, the
        // row shows the post rather than an empty wrapper.
        let post = status.displayStatus
        let text = post.spoilerText.isEmpty ? HTMLText.plainText(from: post.content) : post.spoilerText

        return InteractionNotification(
            accountID: accountID,
            notificationID: notification.id.rawValue,
            kind: kind,
            createdAt: notification.createdAt,
            actorID: account.id,
            actorName: account.bestDisplayName,
            actorHandle: account.acct,
            actorAvatarURLString: account.avatarURLString,
            statusID: post.id.rawValue,
            statusURLString: post.url ?? post.uri,
            statusText: HTMLText.truncating(text, to: 320),
            statusPayload: try? JSONEncoder.mastodon.encode(post),
            isUnseen: isUnseen
        )
    }

    private func cursor(for accountID: UUID) throws -> SyncCursor {
        let key = SyncCursor.key(accountID: accountID, streamKey: Self.streamKey)
        var descriptor = FetchDescriptor<SyncCursor>(predicate: #Predicate { $0.key == key })
        descriptor.fetchLimit = 1
        if let cursor = try modelContext.fetch(descriptor).first {
            return cursor
        }
        let cursor = SyncCursor(accountID: accountID, streamKey: Self.streamKey)
        modelContext.insert(cursor)
        return cursor
    }
}
