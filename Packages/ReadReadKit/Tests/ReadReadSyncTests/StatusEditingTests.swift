import Foundation
import MastodonAPI
import ReadReadModel
import ReadReadSupport
import ReadReadTestSupport
import Testing

@testable import ReadReadSync

/// Editing the reader's own posts, and the language a reply is written in.
@Suite("Status editing")
struct StatusEditingTests {

    private let accountID = UUID(uuidString: "CCCCCCCC-0000-0000-0000-000000000057")!

    private var actor: StatusInteractions.Actor {
        StatusInteractions.Actor(
            id: accountID,
            displayName: "Matze",
            serverURLString: "https://mastodon.social",
            username: "matze"
        )
    }

    private func interactions(_ responses: [StubTransport.Response]) throws -> (StatusInteractions, StubTransport) {
        let keychain = KeychainStore(
            service: "com.kittmedia.ReadRead.tests.\(UUID().uuidString)",
            prefersDataProtectionKeychain: false
        )
        try keychain.setString("tok", for: .mastodonAccessToken, key: accountID.uuidString)
        let transport = StubTransport(responses)
        let http = HTTPClient(transport: transport, policy: RetryPolicy(maxAttempts: 1), clock: TestClock())
        return (StatusInteractions(keychain: keychain, http: http), transport)
    }

    private func statusJSON(media: [String] = [], sensitive: Bool = false, language: String? = "de", poll: Bool = false) -> String {
        let attachments = media.map { #"{"id":"\#($0)","type":"image","url":"https://files.example/\#($0).png"}"# }
        let pollJSON = poll
            ? #"{"id":"9","expires_at":null,"expired":false,"multiple":false,"votes_count":3,"options":[{"title":"Ja","votes_count":3}]}"#
            : "null"
        return """
        {"id":"2001","uri":"https://mastodon.social/users/matze/statuses/2001",
         "created_at":"2026-09-01T09:00:00.000Z",
         "account":{"id":"1","username":"matze","acct":"matze","display_name":"Matze","avatar":"https://x/a.png","url":"https://mastodon.social/@matze","emojis":[]},
         "content":"<p>Hallo.</p>","visibility":"public","sensitive":\(sensitive),"spoiler_text":"",
         "media_attachments":[\(attachments.joined(separator: ","))],"emojis":[],"tags":[],"mentions":[],
         "replies_count":0,"reblogs_count":0,"favourites_count":0,
         "language":\(language.map { "\"\($0)\"" } ?? "null"),"poll":\(pollJSON)}
        """
    }

    // MARK: - Whose post it is

    private let otherID = UUID(uuidString: "CCCCCCCC-0000-0000-0000-000000000099")!

    /// The reader's second account, on another instance.
    private var other: StatusInteractions.Actor {
        StatusInteractions.Actor(
            id: otherID,
            displayName: "Other",
            serverURLString: "https://mastodon.social",
            username: "reader"
        )
    }

    private var dewp: StatusInteractions.Actor {
        StatusInteractions.Actor(
            id: accountID,
            displayName: "Matze",
            serverURLString: "https://dewp.space",
            username: "matze"
        )
    }

    @Test("A post by the account it arrived in is its own", arguments: ["matze", "Matze", "@matze"])
    func ownPost(_ handle: String) {
        #expect(StatusInteractions.author(ofPostBy: handle, arrivedIn: accountID, among: [other, dewp])?.id == accountID)
    }

    /// The case that hid the menu item: the reader's post, seen through their other account,
    /// whose copy is the one the merged lists kept.
    @Test("A post seen through another of the reader's accounts is still theirs", arguments: ["matze@dewp.space", "@Matze@DEWP.space"])
    func ownPostThroughAnotherAccount(_ handle: String) {
        #expect(StatusInteractions.author(ofPostBy: handle, arrivedIn: otherID, among: [other, dewp])?.id == accountID)
    }

    @Test(
        "Anyone else's post is not",
        arguments: ["matze@example.social", "matzen@dewp.space", "matzen", "", "someone", "matze@dewp.space@x"]
    )
    func notOwnPost(_ handle: String) {
        #expect(StatusInteractions.author(ofPostBy: handle, arrivedIn: accountID, among: [other, dewp]) == nil)
    }

    /// A bare handle names an account on the instance the post arrived through, so it is the
    /// owning account or nobody — not a namesake on another server.
    @Test("A bare handle only ever matches the account the post arrived in")
    func bareHandleIsLocal() {
        #expect(StatusInteractions.author(ofPostBy: "matze", arrivedIn: otherID, among: [other, dewp]) == nil)
    }

    @Test("Without a known username nothing counts as the reader's own")
    func unknownUsername() {
        var nameless = dewp
        nameless.username = ""
        #expect(StatusInteractions.author(ofPostBy: "matze", arrivedIn: accountID, among: [nameless]) == nil)
        #expect(StatusInteractions.author(ofPostBy: "matze@dewp.space", arrivedIn: otherID, among: [other, nameless]) == nil)
        #expect(StatusInteractions.author(ofPostBy: nil, arrivedIn: accountID, among: [dewp]) == nil)
    }

    // MARK: - Loading a post to edit

    @Test("A post to edit starts from what was typed, and keeps its media and flags")
    func editablePostIsAssembled() async throws {
        let (interactions, transport) = try interactions([
            .json(statusJSON(media: ["30", "10"], sensitive: true, language: "de")),
            .json(#"{"id":"2001","text":"Hallo @anna, https://example.com/a-long-link","spoiler_text":"Spoiler"}"#),
        ])

        let post = try await interactions.editablePost(statusID: "2001", statusURL: nil, as: actor, isOwningAccount: true)

        #expect(post == StatusInteractions.EditablePost(
            statusID: "2001",
            text: "Hallo @anna, https://example.com/a-long-link",
            spoilerText: "Spoiler",
            language: "de",
            isSensitive: true,
            mediaIDs: ["30", "10"]
        ))
        #expect(await transport.urls == [
            "https://mastodon.social/api/v1/statuses/2001",
            "https://mastodon.social/api/v1/statuses/2001/source",
        ])
    }

    /// Seen through the reader's other account, the row's id is that instance's; the author's own
    /// instance is asked what it calls the post, and that id is the one edited.
    @Test("A post seen through another account is looked up on the author's instance first")
    func editablePostThroughAnotherAccount() async throws {
        let (interactions, transport) = try interactions([
            .json(#"{"accounts":[],"hashtags":[],"statuses":[\#(statusJSON())]}"#),
            .json(statusJSON()),
            .json(#"{"id":"2001","text":"Hallo.","spoiler_text":""}"#),
        ])

        let post = try await interactions.editablePost(
            statusID: "999888",
            statusURL: URL(string: "https://mastodon.social/@matze/2001"),
            as: actor,
            isOwningAccount: false
        )

        #expect(post.statusID == "2001")
        let urls = await transport.urls
        #expect(urls.first?.hasPrefix("https://mastodon.social/api/v2/search?") == true)
        #expect(Array(urls.dropFirst()) == [
            "https://mastodon.social/api/v1/statuses/2001",
            "https://mastodon.social/api/v1/statuses/2001/source",
        ])
    }

    @Test("A post with a poll is not offered for editing, and its source is never asked for")
    func pollIsRefused() async throws {
        let (interactions, transport) = try interactions([.json(statusJSON(poll: true))])

        await #expect(throws: StatusInteractions.Failure.pollNotEditable) {
            _ = try await interactions.editablePost(statusID: "2001", statusURL: nil, as: actor, isOwningAccount: true)
        }
        #expect(await transport.requestCount == 1)
    }

    @Test("A post that is gone says so")
    func deletedPost() async throws {
        let (interactions, _) = try interactions([.status(404)])

        await #expect(throws: StatusInteractions.Failure.notFoundOnInstance(account: "Matze")) {
            _ = try await interactions.editablePost(statusID: "2001", statusURL: nil, as: actor, isOwningAccount: true)
        }
    }

    // MARK: - Saving

    @Test("Saving sends the new text with the post's media, flag and language")
    func editKeepsWhatWasNotChanged() async throws {
        let (interactions, transport) = try interactions([.json(statusJSON())])
        let post = StatusInteractions.EditablePost(
            statusID: "2001", text: "Hallo.", spoilerText: "", language: "de", isSensitive: true, mediaIDs: ["30", "10"]
        )

        try await interactions.edit(StatusInteractions.Edit(text: "Hallo, Welt."), of: post, as: actor)

        let request = try #require(await transport.requests.first)
        #expect(request.httpMethod == "PUT")
        let body = await transport.body(at: 0)
        #expect(body.contains("status=Hallo%2C%20Welt."))
        #expect(body.contains("language=de"))
        #expect(body.contains("sensitive=true"))
        #expect(body.hasSuffix("media_ids%5B%5D=30&media_ids%5B%5D=10"))
    }

    @Test("A language chosen while editing replaces the post's")
    func editChangesLanguage() async throws {
        let (interactions, transport) = try interactions([.json(statusJSON())])
        let post = StatusInteractions.EditablePost(
            statusID: "2001", text: "Hello.", spoilerText: "", language: "de", isSensitive: false, mediaIDs: []
        )

        try await interactions.edit(StatusInteractions.Edit(text: "Hello.", language: "en"), of: post, as: actor)

        #expect((await transport.body(at: 0)).contains("language=en"))
    }

    // MARK: - Deleting

    @Test("Deleting asks the instance to delete the post, once")
    func deletes() async throws {
        let (interactions, transport) = try interactions([.json(statusJSON())])

        let id = try await interactions.delete(statusID: "2001", statusURL: nil, as: actor, isOwningAccount: true)

        #expect(id == "2001")
        let requests = await transport.requests
        #expect(requests.map(\.httpMethod) == ["DELETE"])
        #expect(requests.first?.url?.path == "/api/v1/statuses/2001")
    }

    /// The id on the row belongs to the other account's instance, where it could name any post.
    @Test("A post seen through another account is deleted by the id its author's instance uses")
    func deletesThroughAnotherAccount() async throws {
        let (interactions, transport) = try interactions([
            .json(#"{"accounts":[],"statuses":[\#(statusJSON())],"hashtags":[]}"#),
            .json(statusJSON()),
        ])

        let id = try await interactions.delete(
            statusID: "555",
            statusURL: URL(string: "https://mastodon.social/@matze/2001"),
            as: actor,
            isOwningAccount: false
        )

        #expect(id == "2001")
        #expect(await transport.requests.last?.httpMethod == "DELETE")
        #expect(await transport.requests.last?.url?.path == "/api/v1/statuses/2001")
    }

    @Test("A post that is already gone counts as deleted")
    func deletesWhatIsGone() async throws {
        let (interactions, _) = try interactions([.status(404), .status(404)])

        try await interactions.delete(statusID: "2001", statusURL: nil, as: actor, isOwningAccount: true)
    }

    /// The instance answers 404 for someone else's post too, and that one is still public.
    @Test("A post the instance refuses to delete but still has is a failure")
    func refusedDeletion() async throws {
        let (interactions, _) = try interactions([.status(404), .json(statusJSON())])

        await #expect(throws: StatusInteractions.Failure.notFoundOnInstance(account: "Matze")) {
            try await interactions.delete(statusID: "2001", statusURL: nil, as: actor, isOwningAccount: true)
        }
    }

    @Test("Without an answer about whether the post is gone, deleting fails")
    func unconfirmedDeletion() async throws {
        let (interactions, _) = try interactions([.status(404), .status(500)])

        await #expect(throws: StatusInteractions.Failure.failed) {
            try await interactions.delete(statusID: "2001", statusURL: nil, as: actor, isOwningAccount: true)
        }
    }

    @Test("A token without the permission says so")
    func deletionNotAuthorized() async throws {
        let (interactions, _) = try interactions([.status(403)])

        await #expect(throws: StatusInteractions.Failure.writeNotAuthorized(account: "Matze")) {
            try await interactions.delete(statusID: "2001", statusURL: nil, as: actor, isOwningAccount: true)
        }
    }

    // MARK: - Replying in a language

    @Test("A reply is posted in the language chosen for it")
    func replyCarriesLanguage() async throws {
        let (interactions, transport) = try interactions([.json(statusJSON())])

        let sent = try await interactions.reply(
            StatusInteractions.Reply(text: "Genau.", visibility: .public, language: "de"),
            toStatusID: "110",
            statusURL: nil,
            as: actor,
            isOwningAccount: true
        )

        let body = await transport.body(at: 0)
        #expect(body.contains("language=de"))
        #expect(body.contains("in_reply_to_id=110"))
        #expect(sent.id.rawValue == "2001")
    }
}
