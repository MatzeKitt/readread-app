import Foundation
import ReadReadModel
import SwiftData

/// Keeps the results of stored polls current.
///
/// Needed because the timeline walk never fetches a stored post again — it stops at the first id
/// it already knows — so a poll would otherwise show the tallies it had when the post arrived, for
/// as long as the post is kept. A post read minutes after it was written would show its first few
/// votes for good.
///
/// Asks `GET /api/v1/polls/:id` for each poll that was still open when last fetched. An answer that
/// says the poll has closed is final, so that poll drops out and is never asked about again. Only a
/// handful of polls are open at a time, which keeps this to a few small requests per refresh.
@ModelActor
public actor PollRefresh {

    /// How many polls to ask about per run, newest first.
    ///
    /// Bounded because each one is a request, and this runs after every refresh. Polls past the
    /// bound wait for a later run, and the newest — the ones at the top of the timeline — go first.
    public static let defaultLimit = 40

    /// How old a post may be for its poll to still be asked about.
    ///
    /// A little over the longest poll Mastodon allows, a month, so a poll that closed while the
    /// app was not running still gets its final result once. Bounded at all because a server that
    /// sends a poll without an end — or never marks one closed — would otherwise be asked about it
    /// for as long as the post is kept.
    static let maximumPostAge: TimeInterval = 35 * 24 * 60 * 60

    /// Asks for the current results of one account's open polls, and writes them.
    ///
    /// - Returns: How many polls were updated.
    @discardableResult
    public func refresh(
        accountID: UUID,
        client: MastodonClient,
        limit: Int = defaultLimit,
        now: Date = .now,
        hasTimeRemaining: @escaping @Sendable () -> Bool = { true }
    ) async throws -> Int {
        let statusKind = ItemKind.status.rawValue
        let oldest = now.addingTimeInterval(-Self.maximumPostAge)
        var descriptor = FetchDescriptor<CachedItem>(
            predicate: #Predicate {
                $0.accountID == accountID
                    && $0.kindRaw == statusKind
                    && $0.pollID != nil
                    && $0.pollID != ""
                    && $0.pollIsExpired == false
                    && $0.publishedAt > oldest
            },
            sortBy: [SortDescriptor(\.publishedAt, order: .reverse)]
        )
        descriptor.fetchLimit = limit

        var updated = 0
        for row in try modelContext.fetch(descriptor) {
            guard hasTimeRemaining() else { break }
            guard let pollID = row.pollID else { continue }

            // Thrown errors end the run: offline or unauthorised now means the same for the next
            // poll, and the next refresh asks again.
            guard let answer = try await client.poll(pollID) else {
                // Deleted, or no longer visible to this account. Nothing more will ever come, so
                // the poll stops being asked about; its last known results stay.
                row.pollIsExpired = true
                updated += 1
                continue
            }
            guard let poll = MastodonIngestPlanner.poll(from: answer), poll != row.poll else { continue }
            row.poll = poll
            updated += 1
        }

        if modelContext.hasChanges {
            try modelContext.save()
        }
        return updated
    }
}
