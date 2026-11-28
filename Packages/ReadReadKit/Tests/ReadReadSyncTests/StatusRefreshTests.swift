import Foundation
import ReadReadModel
import ReadReadSupport
import ReadReadTestSupport
import SwiftData
import Testing

@testable import ReadReadSync

/// Fetching the opened post again. The walk never does, so this is how the reading pane gets past
/// the counts, Like state and poll the post had when it arrived.
@Suite("Status refresh")
struct StatusRefreshTests {

    private let accountID = UUID(uuidString: "CCCCCCCC-0000-0000-0000-000000000018")!

    private func makeKeychain() -> KeychainStore {
        KeychainStore(
            service: "com.kittmedia.ReadRead.tests.\(UUID().uuidString)",
            prefersDataProtectionKeychain: false
        )
    }

    private func statusJSON(favourites: Int, favourited: Bool, content: String = "A post.") -> String {
        """
        {
            "id": "2001",
            "uri": "https://mastodon.social/users/a/statuses/2001",
            "created_at": "2026-09-01T09:00:00.000Z",
            "content": "<p>\(content)</p>",
            "visibility": "public", "sensitive": false, "spoiler_text": "",
            "media_attachments": [], "reblog": null,
            "in_reply_to_id": null, "in_reply_to_account_id": null,
            "url": "https://mastodon.social/@a/2001", "poll": null, "card": null,
            "emojis": [], "tags": [], "mentions": [],
            "replies_count": 0, "reblogs_count": 0, "favourites_count": \(favourites),
            "favourited": \(favourited), "reblogged": false,
            "edited_at": null, "language": "en",
            "account": {
                "id": "1", "username": "a", "acct": "a", "display_name": "Ada",
                "avatar": "https://files.example/a.png", "avatar_static": null,
                "url": "https://mastodon.social/@a", "bot": false, "emojis": []
            }
        }
        """
    }

    private var itemID: String { SourceIdentifier.mastodonItem(accountID: accountID, statusID: "2001") }

    /// A store holding the account, its token and the post as it arrived: one favourite, not liked.
    private func setUp(_ responses: [StubTransport.Response]) throws -> (StatusRefresh, ModelContainer, StubTransport) {
        let container = try ReadReadStore.inMemoryContainer()
        let context = ModelContext(container)
        let keychain = makeKeychain()

        context.insert(AccountRecord(
            id: accountID,
            kind: .mastodon,
            displayName: "Test Mastodon",
            serverURLString: "https://mastodon.social",
            username: "matze"
        ))
        let key = SortKey(millis: 1_700_000_000_000, id: itemID)
        context.insert(CachedItem(
            id: itemID,
            sourceID: SourceIdentifier.mastodonHome(accountID: accountID),
            accountID: accountID,
            kind: .status,
            title: "A post.",
            excerpt: "A post.",
            publishedAt: .now,
            sortKey: key,
            ingestKey: key,
            favouriteCount: 1,
            isFavourited: false,
            mastodonPayload: Data(statusJSON(favourites: 1, favourited: false).utf8)
        ))
        try context.save()
        try keychain.setString("tok", for: .mastodonAccessToken, key: accountID.uuidString)

        let transport = StubTransport(responses)
        let refresh = StatusRefresh(
            container: container,
            connections: AccountConnections(
                keychain: keychain,
                http: HTTPClient(transport: transport, policy: RetryPolicy(maxAttempts: 1), clock: TestClock())
            )
        )
        return (refresh, container, transport)
    }

    private func stored(in container: ModelContainer) throws -> CachedItem? {
        let id = itemID
        var descriptor = FetchDescriptor<CachedItem>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try ModelContext(container).fetch(descriptor).first
    }

    @Test("The opened post gets the server's current state")
    func openedPostIsUpdated() async throws {
        let (refresh, container, transport) = try setUp([
            .json(statusJSON(favourites: 12, favourited: true, content: "A post, edited.")),
        ])

        #expect(try await refresh.refresh(itemID: itemID))

        #expect(await transport.requests.first?.url?.path == "/api/v1/statuses/2001")
        let row = try #require(try stored(in: container))
        #expect(row.favouriteCount == 12)
        #expect(row.isFavourited == true)
        #expect(row.contentHTML == "<p>A post, edited.</p>")
    }

    /// The reader may still want to read it; the row is not the server's to take away here.
    @Test("A post gone from the server is left as it was")
    func deletedPostIsKept() async throws {
        let (refresh, container, _) = try setUp([.status(404)])

        #expect(try await refresh.refresh(itemID: itemID) == false)

        let row = try #require(try stored(in: container))
        #expect(row.favouriteCount == 1)
    }

    @Test("A row without a payload is not asked about")
    func rowWithoutPayloadIsSkipped() async throws {
        let (refresh, container, transport) = try setUp([])
        let context = ModelContext(container)
        let id = itemID
        let row = try #require(try context.fetch(FetchDescriptor<CachedItem>(predicate: #Predicate { $0.id == id })).first)
        row.mastodonPayload = nil
        try context.save()

        #expect(try await refresh.refresh(itemID: itemID) == false)
        #expect(await transport.requests.isEmpty)
    }
}
