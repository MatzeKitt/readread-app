import Foundation
import MastodonAPI
import Testing

@testable import ReadReadUI

/// Which of the replies just sent the reading pane shows below the post they answer.
@Suite("Replies just sent")
struct SentRepliesTests {

    private let account = UUID(uuidString: "AAAAAAAA-0000-0000-0000-000000000061")!
    private let otherAccount = UUID(uuidString: "BBBBBBBB-0000-0000-0000-000000000061")!

    private func status(_ id: String, url: String? = nil) throws -> RenderableStatus {
        let body = """
        {"id":"\(id)","uri":"https://example.social/users/x/statuses/\(id)",
         "url":"\(url ?? "https://example.social/@x/\(id)")",
         "created_at":"2026-09-01T09:00:00.000Z",
         "account":{"id":"7","username":"x","acct":"x","display_name":"X","avatar":"https://x/a.png","url":"https://example.social/@x","emojis":[]},
         "content":"<p>Hello.</p>","visibility":"public","sensitive":false,"spoiler_text":"",
         "media_attachments":[],"emojis":[],"tags":[],"mentions":[],
         "replies_count":0,"reblogs_count":0,"favourites_count":0}
        """
        return RenderableStatus(try JSONDecoder.mastodon.decode(MastodonStatus.self, from: Data(body.utf8)))
    }

    @Test("Replies are shown below the post they answer, oldest first, and no other")
    func shownBelowTheirPost() throws {
        var sent = SentReplies()
        sent.record(SentReply(accountID: account, status: try status("10")), to: "post")
        sent.record(SentReply(accountID: account, status: try status("11")), to: "post")

        #expect(sent.replies(to: "post", missingFrom: [], loadedThrough: nil).map(\.status.id) == ["10", "11"])
        #expect(sent.replies(to: "another", missingFrom: [], loadedThrough: nil).isEmpty)
    }

    /// Sending the same draft again after a timeout is answered with the first attempt's post.
    @Test("The same reply recorded twice is shown once")
    func recordedTwice() throws {
        var sent = SentReplies()
        sent.record(SentReply(accountID: account, status: try status("10")), to: "post")
        sent.record(SentReply(accountID: account, status: try status("10")), to: "post")

        #expect(sent.replies(to: "post", missingFrom: [], loadedThrough: nil).count == 1)
    }

    @Test("A reply stays until the loaded conversation has it")
    func givesWayToTheConversation() throws {
        var sent = SentReplies()
        sent.record(SentReply(accountID: account, status: try status("10")), to: "post")

        let without = [try status("9")]
        let with = [try status("9"), try status("10")]
        #expect(sent.replies(to: "post", missingFrom: without, loadedThrough: account).count == 1)
        #expect(sent.replies(to: "post", missingFrom: with, loadedThrough: account).isEmpty)
    }

    @Test("A deleted reply is no longer shown, the others are")
    func deleted() throws {
        var sent = SentReplies()
        sent.record(SentReply(accountID: account, status: try status("10")), to: "post")
        sent.record(SentReply(accountID: account, status: try status("11")), to: "post")

        sent.remove(url: try #require(URL(string: "https://example.social/@x/10")))

        #expect(sent.replies(to: "post", missingFrom: [], loadedThrough: nil).map(\.status.id) == ["11"])
    }

    @Test("A reply sent as another account is recognized by its address")
    func anotherAccount() throws {
        var sent = SentReplies()
        let address = "https://other.social/@me/10"
        sent.record(SentReply(accountID: otherAccount, status: try status("10", url: address)), to: "post")

        // The same id on a different instance is a different post.
        #expect(sent.replies(to: "post", missingFrom: [try status("10")], loadedThrough: account).count == 1)
        #expect(sent.replies(to: "post", missingFrom: [try status("77", url: address)], loadedThrough: account).isEmpty)
    }
}
