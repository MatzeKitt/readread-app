import Foundation
import ReadReadModel
import SwiftData
import Testing

@testable import ReadReadUI

/// A save from a background context reaches the main context's copy of an item only when it is
/// fetched again, and notifies nothing observing it even then — measured, not assumed. The pane and
/// the timeline rows therefore have to fetch and redraw on their own.
@Suite("Stored item revision")
@MainActor
struct StoredItemRevisionTests {

    private let accountID = UUID()

    private func insertPost(into context: ModelContext) throws -> CachedItem {
        let key = SortKey(millis: 1_700_000_000_000, id: "p")
        context.insert(CachedItem(
            id: "p",
            sourceID: "mastodon:acct:home",
            accountID: accountID,
            kind: .status,
            title: "A post.",
            publishedAt: .now,
            sortKey: key,
            ingestKey: key,
            favouriteCount: 1
        ))
        try context.save()
        return try #require(try context.fetch(FetchDescriptor<CachedItem>()).first)
    }

    private func backgroundUpdate(favourites: Int, in container: ModelContainer) async throws {
        let key = SortKey(millis: 1_700_000_000_000, id: "p")
        let sink = SwiftDataIngestSink(modelContainer: container)
        try await sink.refresh(
            items: [IngestedItem(
                id: "p",
                sourceID: "mastodon:acct:home",
                accountID: accountID,
                kind: .status,
                title: "A post.",
                publishedAt: .now,
                sortKey: key,
                ingestKey: key,
                engagement: StatusEngagement(favouriteCount: favourites),
                providerID: "p"
            )],
            requestedAt: .now
        )
    }

    /// Waits for the save notification's hop onto the main actor.
    private func settle(until condition: () -> Bool) async throws {
        for _ in 0..<50 where !condition() {
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @Test("A background save of the post being read is fetched in and counted")
    func backgroundSaveIsPickedUp() async throws {
        let container = try ReadReadStore.inMemoryContainer()
        let item = try insertPost(into: container.mainContext)
        let revision = StoredItemRevision()
        revision.watch(item)

        try await backgroundUpdate(favourites: 9, in: container)
        try await settle { revision.value > 0 }

        #expect(revision.value == 1)
        #expect(item.favouriteCount == 9)
    }

    @Test("Saves of other posts are ignored")
    func otherSavesAreIgnored() async throws {
        let container = try ReadReadStore.inMemoryContainer()
        _ = try insertPost(into: container.mainContext)
        let key = SortKey(millis: 1, id: "q")
        let other = CachedItem(
            id: "q",
            sourceID: "mastodon:acct:home",
            accountID: accountID,
            kind: .status,
            title: "Another.",
            publishedAt: .now,
            sortKey: key,
            ingestKey: key
        )
        container.mainContext.insert(other)
        try container.mainContext.save()
        let revision = StoredItemRevision()
        revision.watch(other)

        try await backgroundUpdate(favourites: 9, in: container)
        try await Task.sleep(for: .milliseconds(200))

        #expect(revision.value == 0)
    }
}
