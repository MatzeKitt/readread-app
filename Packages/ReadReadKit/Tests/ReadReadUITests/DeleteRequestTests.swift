import Foundation
import ReadReadModel
import ReadReadSync
import Testing

@testable import ReadReadUI

/// Which post a confirmed deletion names. Getting it wrong deletes something else, for good.
@Suite("Delete request")
@MainActor
struct DeleteRequestTests {

    private let accountID = UUID()

    private func statusJSON(_ id: String, reblog: String = "null") -> String {
        """
        {"id":"\(id)","uri":"https://dewp.space/users/matze/statuses/\(id)",
         "url":"https://dewp.space/@matze/\(id)",
         "created_at":"2026-09-01T09:00:00.000Z",
         "account":{"id":"7","username":"matze","acct":"matze","display_name":"Matze","avatar":"https://x/a.png","url":"https://dewp.space/@matze","emojis":[]},
         "content":"<p>Hello.</p>","visibility":"public","sensitive":false,"spoiler_text":"",
         "media_attachments":[],"emojis":[],"tags":[],"mentions":[],
         "replies_count":0,"reblogs_count":0,"favourites_count":0,"reblog":\(reblog)}
        """
    }

    private func item(payload: String?) -> CachedItem {
        let key = SortKey(millis: 1_700_000_000_000, id: "row")
        let item = CachedItem(
            id: "row",
            sourceID: "home",
            accountID: accountID,
            kind: .status,
            title: "Hello.",
            authorHandle: "matze",
            publishedAt: .now,
            sortKey: key,
            ingestKey: key
        )
        item.mastodonPayload = payload.map { Data($0.utf8) }
        return item
    }

    private func author(_ id: UUID) -> StatusInteractions.Actor {
        StatusInteractions.Actor(id: id, displayName: "Matze", serverURLString: "https://dewp.space", username: "matze")
    }

    @Test("A boost of the reader's own post names the post, not the boost")
    func boostNamesThePost() throws {
        let composer = StatusComposer()
        let row = item(payload: statusJSON("200", reblog: statusJSON("100")))

        #expect(composer.confirmDelete(of: row, as: author(accountID)))
        let post = try #require(composer.deleteRequest?.post)
        #expect(post.statusID == "100")
        #expect(post.itemID == "row")
        #expect(post.isOwningAccount)
    }

    @Test("A post that arrived in another account is not named by that account's id")
    func otherAccount() throws {
        let composer = StatusComposer()
        #expect(composer.confirmDelete(of: item(payload: statusJSON("100")), as: author(UUID())))
        #expect(composer.deleteRequest?.post.isOwningAccount == false)
    }

    @Test("A row without its payload asks nothing")
    func withoutPayload() {
        let composer = StatusComposer()
        #expect(!composer.confirmDelete(of: item(payload: nil), as: author(accountID)))
        #expect(composer.deleteRequest == nil)
    }
}
