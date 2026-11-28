import Foundation
import ReadReadModel
import SwiftData
import Testing

/// How the store records the status-only columns.
///
/// The counts and the boost attribution are denormalised out of the stored payload so that a
/// timeline row never has to decode a status to draw itself. That only holds if the sink actually
/// writes them — on the insert *and* on the re-ingest an edited post produces.
@Suite("Ingest sink status columns")
struct IngestSinkStatusTests {

    private let accountID = UUID(uuidString: "DDDDDDDD-0000-0000-0000-000000000001")!
    private let streamKey = "home"

    private func item(
        id: String,
        engagement: StatusEngagement?,
        linkCard: LinkCard? = nil,
        poll: StatusPoll? = nil
    ) -> IngestedItem {
        IngestedItem(
            id: id,
            sourceID: "mastodon:\(accountID):home",
            accountID: accountID,
            kind: .status,
            title: "A post.",
            excerpt: "A post.",
            publishedAt: Date(timeIntervalSince1970: 1_700_000_000),
            sortKey: SortKey(millis: 1_700_000_000_000, id: id),
            ingestKey: SortKey(millis: 1_700_000_000_000, id: id),
            linkCard: linkCard,
            poll: poll,
            engagement: engagement,
            providerID: id
        )
    }

    private let card = LinkCard(
        urlString: "https://www.example.com/a-piece",
        title: "A headline",
        summary: "A blurb.",
        imageURLString: "https://cdn.example.com/og.png"
    )

    private func commit(_ items: [IngestedItem], to sink: SwiftDataIngestSink) async throws {
        _ = try await sink.commit(
            items: items,
            accountID: accountID,
            streamKey: streamKey,
            resumeContinuation: "",
            pendingHighestSeenID: items.last?.providerID ?? ""
        )
    }

    private func stored(_ id: String, in container: ModelContainer) throws -> CachedItem? {
        let context = ModelContext(container)
        var descriptor = FetchDescriptor<CachedItem>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first
    }

    @Test("A boost stores the booster's name")
    func boosterIsStored() async throws {
        let container = try ReadReadStore.inMemoryContainer()
        let sink = SwiftDataIngestSink(modelContainer: container)

        try await commit([item(id: "a", engagement: StatusEngagement(boostedByName: "Marie Curie"))], to: sink)

        #expect(try stored("a", in: container)?.boostedByName == "Marie Curie")
    }

    /// Empty rather than nil, because nil means *not yet known* and is what `StatusBackfill`
    /// searches for. A freshly ingested post is known — it is simply not a boost — and leaving it
    /// nil would put every new post into a backfill pass that has nothing to recover.
    @Test("A post that is not a boost stores an answer, not an absence")
    func directPostStoresAnAnswer() async throws {
        let container = try ReadReadStore.inMemoryContainer()
        let sink = SwiftDataIngestSink(modelContainer: container)

        try await commit([item(id: "b", engagement: StatusEngagement())], to: sink)

        #expect(try stored("b", in: container)?.boostedByName == "")
    }

    /// An edited post is re-ingested over its own row, which is the path that has to fill the
    /// column for anything already in the store.
    @Test("Re-ingesting a row fills in the attribution")
    func reingestFillsTheColumn() async throws {
        let container = try ReadReadStore.inMemoryContainer()
        let sink = SwiftDataIngestSink(modelContainer: container)

        // As an older build would have written it: no engagement recorded at all.
        try await commit([item(id: "c", engagement: nil)], to: sink)
        #expect(try stored("c", in: container)?.boostedByName == nil)

        try await commit([item(id: "c", engagement: StatusEngagement(boostedByName: "Ada Lovelace"))], to: sink)

        #expect(try stored("c", in: container)?.boostedByName == "Ada Lovelace")
    }

    /// An article has no such notion, and inventing an empty answer for one would put it in the
    /// backfill's way.
    @Test("An article records nothing")
    func articleRecordsNothing() async throws {
        let container = try ReadReadStore.inMemoryContainer()
        let sink = SwiftDataIngestSink(modelContainer: container)

        var article = item(id: "d", engagement: nil)
        article.kind = .article

        try await commit([article], to: sink)

        #expect(try stored("d", in: container)?.boostedByName == nil)
    }

    // MARK: - Link previews

    @Test("A post's link preview is stored as columns")
    func cardIsStored() async throws {
        let container = try ReadReadStore.inMemoryContainer()
        let sink = SwiftDataIngestSink(modelContainer: container)

        try await commit([item(id: "e", engagement: StatusEngagement(), linkCard: card)], to: sink)

        #expect(try stored("e", in: container)?.linkCard == card)
    }

    /// Most posts link to nothing, so "examined, no card" has to be a stored answer — otherwise
    /// the backfill re-decodes every cardless post on every launch.
    @Test("A post with no link is stored as examined")
    func cardlessPostIsExamined() async throws {
        let container = try ReadReadStore.inMemoryContainer()
        let sink = SwiftDataIngestSink(modelContainer: container)

        try await commit([item(id: "f", engagement: StatusEngagement())], to: sink)

        #expect(try stored("f", in: container)?.cardURLString == "")
    }

    /// An instance often resolves a card minutes after the post arrived, so the re-ingest is where
    /// one first appears.
    @Test("A card that appears later is picked up on the next ingest")
    func cardAppearsOnReingest() async throws {
        let container = try ReadReadStore.inMemoryContainer()
        let sink = SwiftDataIngestSink(modelContainer: container)

        try await commit([item(id: "g", engagement: StatusEngagement())], to: sink)
        try await commit([item(id: "g", engagement: StatusEngagement(), linkCard: card)], to: sink)

        #expect(try stored("g", in: container)?.linkCard == card)
    }

    @Test("An article gets no card column at all")
    func articleHasNoCardColumn() async throws {
        let container = try ReadReadStore.inMemoryContainer()
        let sink = SwiftDataIngestSink(modelContainer: container)

        var article = item(id: "h", engagement: nil)
        article.kind = .article

        try await commit([article], to: sink)

        #expect(try stored("h", in: container)?.cardURLString == nil)
    }

    // MARK: - Refreshing stored rows

    private func cursor(in container: ModelContainer) throws -> SyncCursor? {
        try ModelContext(container).fetch(FetchDescriptor<SyncCursor>()).first
    }

    @Test("A refresh updates a stored row's live state")
    func refreshUpdatesStoredRow() async throws {
        let container = try ReadReadStore.inMemoryContainer()
        let sink = SwiftDataIngestSink(modelContainer: container)
        try await commit([item(id: "r1", engagement: StatusEngagement(favouriteCount: 1))], to: sink)

        let closed = poll(votes: [5, 2], expired: true)
        let updated = try await sink.refresh(
            items: [item(
                id: "r1",
                engagement: StatusEngagement(favouriteCount: 9, isFavourited: true),
                linkCard: card,
                poll: closed
            )],
            requestedAt: .now
        )

        #expect(updated == 1)
        let row = try #require(try stored("r1", in: container))
        #expect(row.favouriteCount == 9)
        #expect(row.isFavourited == true)
        #expect(row.poll == closed)
        #expect(row.linkCard == card)
    }

    /// Retention may have pruned it; writing it back would undo that.
    @Test("A refresh never inserts a row")
    func refreshNeverInserts() async throws {
        let container = try ReadReadStore.inMemoryContainer()
        let sink = SwiftDataIngestSink(modelContainer: container)

        let updated = try await sink.refresh(items: [item(id: "r2", engagement: StatusEngagement())], requestedAt: .now)

        #expect(updated == 0)
        #expect(try stored("r2", in: container) == nil)
    }

    @Test("A refresh moves no cursor and keeps the arrival judgement")
    func refreshLeavesCursorAndArrival() async throws {
        let container = try ReadReadStore.inMemoryContainer()
        let sink = SwiftDataIngestSink(modelContainer: container)
        try await commit([item(id: "r3", engagement: StatusEngagement())], to: sink)
        let before = try #require(try cursor(in: container))
        let (continuation, pending) = (before.resumeContinuation, before.pendingHighestSeenID)

        let context = ModelContext(container)
        let row = try #require(try context.fetch(FetchDescriptor<CachedItem>()).first)
        row.arrivedLate = true
        try context.save()

        try await sink.refresh(items: [item(id: "r3", engagement: StatusEngagement(replyCount: 4))], requestedAt: .now)

        let after = try #require(try cursor(in: container))
        #expect(after.resumeContinuation == continuation)
        #expect(after.pendingHighestSeenID == pending)
        #expect(try stored("r3", in: container)?.arrivedLate == true)
        #expect(try stored("r3", in: container)?.replyCount == 4)
    }

    /// The race the column exists for: a refresh asked before the reader pressed Like, answered
    /// after the server's answer to the Like was written.
    @Test("A refresh older than the reader's last action keeps the counts and flags")
    func refreshOlderThanInteractionKeepsEngagement() async throws {
        let container = try ReadReadStore.inMemoryContainer()
        let sink = SwiftDataIngestSink(modelContainer: container)
        try await commit([item(id: "r4", engagement: StatusEngagement(favouriteCount: 1))], to: sink)

        let requestedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let context = ModelContext(container)
        let row = try #require(try context.fetch(FetchDescriptor<CachedItem>()).first)
        row.favouriteCount = 2
        row.isFavourited = true
        row.interactedAt = requestedAt.addingTimeInterval(1)
        try context.save()

        let closed = poll(votes: [1], expired: true)
        try await sink.refresh(
            items: [item(id: "r4", engagement: StatusEngagement(favouriteCount: 1, isFavourited: false), poll: closed)],
            requestedAt: requestedAt
        )

        let refreshed = try #require(try stored("r4", in: container))
        #expect(refreshed.favouriteCount == 2)
        #expect(refreshed.isFavourited == true)
        // Everything the action did not touch is still taken.
        #expect(refreshed.poll == closed)
    }

    @Test("A refresh newer than the reader's last action takes the counts")
    func refreshNewerThanInteractionTakesEngagement() async throws {
        let container = try ReadReadStore.inMemoryContainer()
        let sink = SwiftDataIngestSink(modelContainer: container)
        try await commit([item(id: "r5", engagement: StatusEngagement(favouriteCount: 1))], to: sink)

        let requestedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let context = ModelContext(container)
        let row = try #require(try context.fetch(FetchDescriptor<CachedItem>()).first)
        row.interactedAt = requestedAt.addingTimeInterval(-1)
        try context.save()

        try await sink.refresh(
            items: [item(id: "r5", engagement: StatusEngagement(favouriteCount: 7))],
            requestedAt: requestedAt
        )

        #expect(try stored("r5", in: container)?.favouriteCount == 7)
    }

    /// Assigning even equal values marks a row changed, and a save makes every open timeline
    /// re-measure it — on every refresh, for every post on the newest page.
    @Test("An unchanged copy is not written")
    func unchangedCopyIsSkipped() async throws {
        let container = try ReadReadStore.inMemoryContainer()
        let sink = SwiftDataIngestSink(modelContainer: container)
        var copy = item(id: "r6", engagement: StatusEngagement(favouriteCount: 1))
        copy.mastodonPayload = Data("{\"same\":true}".utf8)
        try await commit([copy], to: sink)

        #expect(try await sink.refresh(items: [copy], requestedAt: .now) == 0)
    }

    // MARK: - Polls

    private func poll(votes: [Int?], expired: Bool = false) -> StatusPoll {
        StatusPoll(
            id: "77",
            options: votes.enumerated().map { StatusPoll.Option(title: "Option \($0.offset)", votes: $0.element) },
            votesCount: votes.compactMap { $0 }.reduce(0, +),
            isExpired: expired,
            allowsMultiple: true,
            expiresAt: Date(timeIntervalSince1970: 1_700_086_400)
        )
    }

    @Test("A post's poll is stored as columns and read back whole")
    func pollIsStored() async throws {
        let container = try ReadReadStore.inMemoryContainer()
        let sink = SwiftDataIngestSink(modelContainer: container)
        let expected = poll(votes: [nil, nil])

        try await commit([item(id: "p1", engagement: StatusEngagement(), poll: expected)], to: sink)

        // Hidden tallies included: nil must come back as nil, not as zero votes.
        #expect(try stored("p1", in: container)?.poll == expected)
    }

    /// Nearly no post has a poll, so "examined, none" has to be a stored answer — otherwise the
    /// backfill re-decodes every post on every launch.
    @Test("A post with no poll is stored as examined")
    func pollessPostIsExamined() async throws {
        let container = try ReadReadStore.inMemoryContainer()
        let sink = SwiftDataIngestSink(modelContainer: container)

        try await commit([item(id: "p2", engagement: StatusEngagement())], to: sink)

        #expect(try stored("p2", in: container)?.pollID == "")
        #expect(try stored("p2", in: container)?.poll == nil)
    }

    /// The tallies move while the poll runs, and the row only learns them from a re-ingest.
    @Test("A re-ingest refreshes the tallies")
    func pollRefreshesOnReingest() async throws {
        let container = try ReadReadStore.inMemoryContainer()
        let sink = SwiftDataIngestSink(modelContainer: container)
        let closed = poll(votes: [5, 2], expired: true)

        try await commit([item(id: "p3", engagement: StatusEngagement(), poll: poll(votes: [nil, nil]))], to: sink)
        try await commit([item(id: "p3", engagement: StatusEngagement(), poll: closed)], to: sink)

        #expect(try stored("p3", in: container)?.poll == closed)
    }

    @Test("An article gets no poll column at all")
    func articleHasNoPollColumn() async throws {
        let container = try ReadReadStore.inMemoryContainer()
        let sink = SwiftDataIngestSink(modelContainer: container)

        var article = item(id: "p4", engagement: nil)
        article.kind = .article

        try await commit([article], to: sink)

        #expect(try stored("p4", in: container)?.pollID == nil)
    }

    // MARK: - Like and Boost state

    @Test("The reader's own state is stored")
    func interactionStateIsStored() async throws {
        let container = try ReadReadStore.inMemoryContainer()
        let sink = SwiftDataIngestSink(modelContainer: container)

        try await commit(
            [item(id: "i", engagement: StatusEngagement(isFavourited: true, isReblogged: false))],
            to: sink
        )

        #expect(try stored("i", in: container)?.isFavourited == true)
        #expect(try stored("i", in: container)?.isReblogged == false)
    }

    /// Unlike the counts, which are refreshed unconditionally. A missing answer is not the same as
    /// "no longer favourited", and overwriting a known `true` with nil would make a post the reader
    /// has liked offer Like again after every refresh.
    @Test("A refresh that omits the state does not erase it")
    func omittedStateIsNotErased() async throws {
        let container = try ReadReadStore.inMemoryContainer()
        let sink = SwiftDataIngestSink(modelContainer: container)

        try await commit([item(id: "j", engagement: StatusEngagement(isFavourited: true))], to: sink)
        try await commit(
            [item(id: "j", engagement: StatusEngagement(favouriteCount: 12, isFavourited: nil))],
            to: sink
        )

        let row = try #require(try stored("j", in: container))
        // The count is a live property of the post and is taken as given.
        #expect(row.favouriteCount == 12)
        // The flag is not, and the previous answer stands.
        #expect(row.isFavourited == true)
    }

    /// The other direction has to work too: unliking from another client shows up as `false`, and
    /// that is an answer, not an absence.
    @Test("A refresh that says false is believed")
    func falseIsAnAnswer() async throws {
        let container = try ReadReadStore.inMemoryContainer()
        let sink = SwiftDataIngestSink(modelContainer: container)

        try await commit([item(id: "k", engagement: StatusEngagement(isFavourited: true))], to: sink)
        try await commit([item(id: "k", engagement: StatusEngagement(isFavourited: false))], to: sink)

        #expect(try stored("k", in: container)?.isFavourited == false)
    }

    // MARK: - Reply parents

    private let parent = ReplyParent(
        authorName: "Grace",
        authorHandle: "grace@example.social",
        avatarURLString: "https://files.example/g.png",
        text: "Tabs are better"
    )

    private func reply(id: String, lookup: ReplyParentLookup?) -> IngestedItem {
        var reply = item(id: id, engagement: StatusEngagement(inReplyToStatusID: "5"))
        reply.replyParent = lookup
        return reply
    }

    @Test("A reply stores the post it answers")
    func replyParentIsStored() async throws {
        let container = try ReadReadStore.inMemoryContainer()
        let sink = SwiftDataIngestSink(modelContainer: container)

        try await commit([reply(id: "r", lookup: .found(parent, payload: Data("{}".utf8)))], to: sink)

        let row = try stored("r", in: container)
        #expect(row?.replyParent == parent)
        #expect(row?.replyParentPayload == Data("{}".utf8))
    }

    /// A re-ingest that ran out of time before it could look the parent up again says nothing about
    /// the parent. Taking that as "none" would blank a parent the row already had.
    @Test("A re-ingest that did not look keeps the parent already stored")
    func replyParentSurvivesAnUnlookedReingest() async throws {
        let container = try ReadReadStore.inMemoryContainer()
        let sink = SwiftDataIngestSink(modelContainer: container)

        try await commit([reply(id: "s", lookup: .found(parent, payload: nil))], to: sink)
        try await commit([reply(id: "s", lookup: nil)], to: sink)

        #expect(try stored("s", in: container)?.replyParent == parent)
    }

    /// Empty rather than nil, which is what keeps `ReplyParentBackfill` from asking for a deleted
    /// post after every refresh.
    @Test("A parent that is gone is recorded as an answer")
    func goneParentStoresAnAnswer() async throws {
        let container = try ReadReadStore.inMemoryContainer()
        let sink = SwiftDataIngestSink(modelContainer: container)

        try await commit([reply(id: "t", lookup: .unavailable)], to: sink)

        let row = try stored("t", in: container)
        #expect(row?.replyParentAuthorName == "")
        #expect(row?.replyParent == nil)
    }
}
