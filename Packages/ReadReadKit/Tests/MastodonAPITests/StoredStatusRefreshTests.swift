import Foundation
import ReadReadModel
import ReadReadSupport
import ReadReadTestSupport
import SwiftData
import Testing

@testable import MastodonAPI

/// Keeping stored posts current, which the walk alone never does: it stops at the first id it
/// already knows, so a stored post's counts, flags and poll would stay as they were on arrival.
@Suite("Stored status refresh")
struct StoredStatusRefreshTests {

    private let accountID = UUID(uuidString: "EEEEEEEE-0000-0000-0000-000000000018")!

    private func makeClient(_ transport: StubTransport) -> MastodonClient {
        MastodonClient(
            instanceURL: URL(string: "https://mastodon.social")!,
            accessToken: "tok",
            http: HTTPClient(transport: transport, policy: RetryPolicy(maxAttempts: 1), clock: TestClock())
        )
    }

    private func statusJSON(id: String, favourites: Int = 0) -> String {
        """
        {
            "id": "\(id)",
            "uri": "https://mastodon.social/users/a/statuses/\(id)",
            "created_at": "2026-09-03T12:00:00.000Z",
            "content": "<p>Post \(id)</p>",
            "visibility": "public", "sensitive": false, "spoiler_text": "",
            "media_attachments": [], "reblog": null,
            "in_reply_to_id": null, "in_reply_to_account_id": null,
            "url": "https://mastodon.social/@a/\(id)", "poll": null, "card": null,
            "emojis": [], "tags": [], "mentions": [],
            "replies_count": 0, "reblogs_count": 0, "favourites_count": \(favourites),
            "edited_at": null, "language": "en",
            "account": {
                "id": "1", "username": "a", "acct": "a@mastodon.social", "display_name": "Ada",
                "avatar": "https://files.example/a.png", "avatar_static": null,
                "url": "https://mastodon.social/@a", "bot": false, "emojis": []
            }
        }
        """
    }

    private func itemID(_ statusID: String) -> String {
        SourceIdentifier.mastodonItem(accountID: accountID, statusID: statusID)
    }

    // MARK: - The page the walk already has

    @Test("The stored posts on the stop-line page are refreshed, not committed")
    func stopLinePageIsRefreshed() async throws {
        let page = ["103", "102", "101", "100", "99"].map { statusJSON(id: $0, favourites: 5) }
        let transport = StubTransport([.json("[\(page.joined(separator: ","))]")])
        let sink = RecordingIngestSink(
            initialState: IngestCursorState(highestSeenID: "101"),
            accountID: accountID,
            streamKey: MastodonIngestPlanner.homeStreamKey
        )
        let planner = MastodonIngestPlanner(client: makeClient(transport), sink: sink, accountID: accountID)

        _ = try await planner.ingest(historyWindowDays: HistoryWindow.unlimited)

        #expect(await sink.commits.first?.itemIDs == [itemID("103"), itemID("102")])
        // The stop line itself and everything below it on the page.
        #expect(await sink.refreshes == [[itemID("101"), itemID("100"), itemID("99")]])
        // No extra request: the page was already in hand.
        #expect(await transport.requests.count == 1)
    }

    @Test("A walk without a stop line refreshes nothing")
    func firstWalkRefreshesNothing() async throws {
        let transport = StubTransport([.json("[\(statusJSON(id: "5"))]")])
        let sink = RecordingIngestSink(accountID: accountID, streamKey: MastodonIngestPlanner.homeStreamKey)
        let planner = MastodonIngestPlanner(client: makeClient(transport), sink: sink, accountID: accountID)

        _ = try await planner.ingest(historyWindowDays: HistoryWindow.unlimited)

        #expect(await sink.refreshes.isEmpty)
    }

    // MARK: - Polls

    private func pollJSON(expired: Bool, votes: [Int?] = [3, 1]) -> String {
        let options = votes
            .enumerated()
            .map { #"{"title": "o\#($0.offset)", "votes_count": \#($0.element.map(String.init) ?? "null")}"# }
            .joined(separator: ",")
        return """
        {
            "id": "P", "expires_at": "2026-09-04T12:00:00.000Z", "expired": \(expired),
            "multiple": false, "votes_count": \(votes.compactMap { $0 }.reduce(0, +)), "voters_count": null,
            "options": [\(options)]
        }
        """
    }

    private let now = ISO8601DateFormatter().date(from: "2026-09-05T12:00:00Z")!

    private func row(id: String, poll: StatusPoll?, publishedAt: Date? = nil) -> CachedItem {
        let published = publishedAt ?? now.addingTimeInterval(-86_400)
        let key = SortKey(millis: published.millisecondsSinceEpoch, id: itemID(id))
        return CachedItem(
            id: itemID(id),
            sourceID: SourceIdentifier.mastodonHome(accountID: accountID),
            accountID: accountID,
            kind: .status,
            title: "A question",
            publishedAt: published,
            sortKey: key,
            ingestKey: key,
            poll: poll
        )
    }

    private func openPoll(id: String = "P") -> StatusPoll {
        StatusPoll(
            id: id,
            options: [StatusPoll.Option(title: "o0"), StatusPoll.Option(title: "o1")],
            votesCount: 2,
            expiresAt: ISO8601DateFormatter().date(from: "2026-09-04T12:00:00Z")
        )
    }

    private func store(_ rows: [CachedItem]) throws -> ModelContainer {
        let container = try ReadReadStore.inMemoryContainer()
        let context = ModelContext(container)
        rows.forEach(context.insert)
        try context.save()
        return container
    }

    private func stored(_ statusID: String, in container: ModelContainer) throws -> CachedItem? {
        let id = itemID(statusID)
        var descriptor = FetchDescriptor<CachedItem>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try ModelContext(container).fetch(descriptor).first
    }

    @Test("An open poll gets its current results")
    func openPollIsRefreshed() async throws {
        let container = try store([row(id: "1", poll: openPoll())])
        let transport = StubTransport([.json(pollJSON(expired: false, votes: [7, 2]))])

        let updated = try await PollRefresh(modelContainer: container)
            .refresh(accountID: accountID, client: makeClient(transport), now: now)

        #expect(updated == 1)
        #expect(await transport.requests.first?.url?.path == "/api/v1/polls/P")
        let poll = try #require(try stored("1", in: container)?.poll)
        #expect(poll.options.map(\.votes) == [7, 2])
        #expect(poll.votesCount == 9)
    }

    /// A closed poll's results are final, so it drops out for good.
    @Test("A poll the server reports closed is never asked about again")
    func closedPollIsFinal() async throws {
        let container = try store([row(id: "1", poll: openPoll())])
        let transport = StubTransport([.json(pollJSON(expired: true))])
        let refresh = PollRefresh(modelContainer: container)

        _ = try await refresh.refresh(accountID: accountID, client: makeClient(transport), now: now)
        // A second request would be unscripted, and fail the run.
        #expect(try await refresh.refresh(accountID: accountID, client: makeClient(transport), now: now) == 0)

        #expect(try stored("1", in: container)?.pollIsExpired == true)
        #expect(await transport.requests.count == 1)
    }

    @Test("A poll whose post is gone stops being asked about, and keeps its results")
    func deletedPollStops() async throws {
        let container = try store([row(id: "1", poll: openPoll())])
        let transport = StubTransport([.status(404)])

        _ = try await PollRefresh(modelContainer: container)
            .refresh(accountID: accountID, client: makeClient(transport), now: now)

        let row = try #require(try stored("1", in: container))
        #expect(row.pollIsExpired)
        #expect(row.poll?.votesCount == 2)
    }

    @Test("Closed polls, posts without one, old posts and other accounts are not asked about")
    func onlyOpenRecentPollsAreAsked() async throws {
        var closed = openPoll()
        closed.isExpired = true
        let stranger = CachedItem(
            id: "mastodon:other:9",
            sourceID: "mastodon:other:home",
            accountID: UUID(),
            kind: .status,
            title: "Not this account's",
            publishedAt: now,
            sortKey: SortKey(millis: 1, id: "o"),
            ingestKey: SortKey(millis: 1, id: "o"),
            poll: openPoll()
        )
        let container = try store([
            row(id: "1", poll: closed),
            row(id: "2", poll: nil),
            row(id: "3", poll: openPoll(), publishedAt: now.addingTimeInterval(-40 * 86_400)),
            stranger,
        ])
        // No responses scripted: any request fails the run.
        let transport = StubTransport()

        let updated = try await PollRefresh(modelContainer: container)
            .refresh(accountID: accountID, client: makeClient(transport), now: now)

        #expect(updated == 0)
        #expect(await transport.requests.isEmpty)
    }
}
