import Foundation
import ReadReadModel
import ReadReadSupport
import ReadReadTestSupport
import SwiftData
import Testing

@testable import MastodonAPI

/// Likes and boosts of the reader's own posts: fetched by type, stored as their own rows, and
/// counted only once the app has been looking.
@Suite("Interaction notifications")
struct InteractionNotificationIngestTests {

    private let accountID = UUID(uuidString: "CCCCCCCC-0000-0000-0000-000000000053")!

    private func statusJSON(id: String, spoiler: String = "") -> String {
        """
        {
            "id": "\(id)",
            "uri": "https://mastodon.social/users/matze/statuses/\(id)",
            "created_at": "2026-09-01T10:00:00.000Z",
            "content": "<p>My post \(id).</p>",
            "visibility": "public", "sensitive": false, "spoiler_text": "\(spoiler)",
            "media_attachments": [], "reblog": null,
            "in_reply_to_id": null, "in_reply_to_account_id": null,
            "url": "https://mastodon.social/@matze/\(id)", "poll": null, "card": null,
            "emojis": [], "tags": [], "mentions": [],
            "replies_count": 0, "reblogs_count": 1, "favourites_count": 1,
            "edited_at": null, "language": "en",
            "account": {
                "id": "1", "username": "matze", "acct": "matze", "display_name": "Matze",
                "avatar": "https://files.example/m.png", "avatar_static": null,
                "url": "https://mastodon.social/@matze", "bot": false, "emojis": []
            }
        }
        """
    }

    private func notificationJSON(
        id: String,
        type: String = "favourite",
        statusID: String = "111",
        spoiler: String = ""
    ) -> String {
        """
        {
            "id": "\(id)",
            "type": "\(type)",
            "created_at": "2026-09-03T10:00:\(String(format: "%02d", Int(id)! % 60)).000Z",
            "account": {
                "id": "77", "username": "ada", "acct": "ada@other.example", "display_name": "Ada",
                "avatar": "https://files.example/a.png", "avatar_static": null,
                "url": "https://other.example/@ada", "bot": false, "emojis": []
            },
            "status": \(statusJSON(id: statusID, spoiler: spoiler))
        }
        """
    }

    private func page(_ notifications: [String], nextMaxID: String? = nil) -> StubTransport.Response {
        let headers = nextMaxID.map {
            ["Link": "<https://mastodon.social/api/v1/notifications?max_id=\($0)>; rel=\"next\""]
        } ?? [:]
        return .statusWithHeaders(200, headers: headers, body: "[\(notifications.joined(separator: ","))]")
    }

    private func makeClient(_ transport: StubTransport) -> MastodonClient {
        MastodonClient(
            instanceURL: URL(string: "https://mastodon.social")!,
            accessToken: "tok",
            http: HTTPClient(transport: transport, policy: RetryPolicy(maxAttempts: 1), clock: TestClock())
        )
    }

    private func makeContainer() throws -> ModelContainer {
        let container = try ReadReadStore.inMemoryContainer()
        let context = ModelContext(container)
        let account = AccountRecord(
            id: accountID,
            kind: .mastodon,
            displayName: "Mastodon",
            serverURLString: "https://mastodon.social",
            username: "matze"
        )
        context.insert(account)
        try context.save()
        return container
    }

    private func stored(in container: ModelContainer) throws -> [InteractionNotification] {
        try ModelContext(container).fetch(FetchDescriptor<InteractionNotification>(
            sortBy: [SortDescriptor(\.sortKeyRaw, order: .reverse)]
        ))
    }

    // MARK: - Request

    @Test("Likes and boosts are asked for by type")
    func requestShape() async throws {
        let transport = StubTransport([page([])])
        _ = try await makeClient(transport).interactionNotifications()

        let url = try #require(await transport.urls.first)
        #expect(url.hasPrefix("https://mastodon.social/api/v1/notifications?"))
        #expect(url.contains("favourite"))
        #expect(url.contains("reblog"))
        #expect(!url.contains("mention"))
        #expect(await transport.queryItems(at: 0)["limit"] == "40")
    }

    // MARK: - Walk

    /// Everything on the first page happened before the app was looking. Counting it would greet
    /// the reader with a badge for likes they saw elsewhere long ago.
    @Test("The first run fetches one page and stores it already seen")
    func firstRunIsSeen() async throws {
        let container = try makeContainer()
        let transport = StubTransport([
            page([notificationJSON(id: "20"), notificationJSON(id: "19", type: "reblog")], nextMaxID: "19"),
        ])

        let count = try await InteractionNotificationIngest(modelContainer: container)
            .ingest(accountID: accountID, client: makeClient(transport))

        #expect(count == 2)
        #expect(await transport.requestCount == 1)
        let rows = try stored(in: container)
        #expect(rows.map(\.notificationID) == ["20", "19"])
        #expect(rows.allSatisfy { !$0.isUnseen })
        #expect(rows.map(\.kind) == [.favourite, .reblog])
        #expect(try InteractionNotifications.unseenCount(in: ModelContext(container)) == 0)
    }

    @Test("A later run stores what is new as unseen, and stops at what it already has")
    func laterRunCountsNew() async throws {
        let container = try makeContainer()
        let ingest = InteractionNotificationIngest(modelContainer: container)

        try await ingest.ingest(
            accountID: accountID,
            client: makeClient(StubTransport([page([notificationJSON(id: "20")])]))
        )

        let transport = StubTransport([
            page([notificationJSON(id: "22"), notificationJSON(id: "21"), notificationJSON(id: "20")], nextMaxID: "20"),
        ])
        let count = try await ingest.ingest(accountID: accountID, client: makeClient(transport))

        #expect(count == 2)
        // Stopped at the stop line rather than following the `next` link past it.
        #expect(await transport.requestCount == 1)
        let rows = try stored(in: container)
        #expect(rows.map(\.notificationID) == ["22", "21", "20"])
        #expect(rows.map(\.isUnseen) == [true, true, false])
        #expect(try InteractionNotifications.unseenCount(in: ModelContext(container)) == 2)
    }

    @Test("A later run follows pages down to the stop line")
    func laterRunPages() async throws {
        let container = try makeContainer()
        let ingest = InteractionNotificationIngest(modelContainer: container)
        try await ingest.ingest(
            accountID: accountID,
            client: makeClient(StubTransport([page([notificationJSON(id: "10")])]))
        )

        let transport = StubTransport([
            page([notificationJSON(id: "13"), notificationJSON(id: "12")], nextMaxID: "12"),
            page([notificationJSON(id: "11"), notificationJSON(id: "10")], nextMaxID: "10"),
        ])
        let count = try await ingest.ingest(accountID: accountID, client: makeClient(transport), pageSize: 2)

        #expect(count == 3)
        #expect(await transport.requestCount == 2)
        #expect(await transport.queryItems(at: 1)["max_id"] == "12")
    }

    /// A stop line raised past pages that were never fetched would skip them for good.
    @Test("A run that runs out of time stores nothing and keeps its stop line")
    func outOfTimeStoresNothing() async throws {
        let container = try makeContainer()
        let ingest = InteractionNotificationIngest(modelContainer: container)
        try await ingest.ingest(
            accountID: accountID,
            client: makeClient(StubTransport([page([notificationJSON(id: "10")])]))
        )

        let count = try await ingest.ingest(
            accountID: accountID,
            client: makeClient(StubTransport([page([notificationJSON(id: "11")])])),
            hasTimeRemaining: { false }
        )

        #expect(count == 0)
        #expect(try stored(in: container).map(\.notificationID) == ["10"])
    }

    /// An instance older than `types[]` answers with every kind.
    @Test("Anything but a like or a boost is left out")
    func otherTypesAreDropped() async throws {
        let container = try makeContainer()
        let transport = StubTransport([
            page([
                notificationJSON(id: "30", type: "mention"),
                notificationJSON(id: "29", type: "follow"),
                notificationJSON(id: "28", type: "favourite"),
            ]),
        ])

        try await InteractionNotificationIngest(modelContainer: container)
            .ingest(accountID: accountID, client: makeClient(transport))

        #expect(try stored(in: container).map(\.notificationID) == ["28"])
    }

    @Test("A row carries who acted and the post, with its warning in place of its text")
    func rowShape() throws {
        let data = Data(notificationJSON(id: "40", type: "reblog", statusID: "555", spoiler: "Spoilers").utf8)
        let notification = try JSONDecoder.mastodon.decode(MastodonNotification.self, from: data)

        let row = try #require(InteractionNotificationIngest.row(for: notification, accountID: accountID, isUnseen: true))

        #expect(row.kind == .reblog)
        #expect(row.actorName == "Ada")
        #expect(row.actorHandle == "ada@other.example")
        #expect(row.actorID == "77")
        #expect(row.statusID == "555")
        #expect(row.statusItemID == SourceIdentifier.mastodonItem(accountID: accountID, statusID: "555"))
        #expect(row.statusURLString == "https://mastodon.social/@matze/555")
        #expect(row.statusText == "Spoilers")
        #expect(row.statusPayload != nil)
    }
}
