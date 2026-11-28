import Foundation
import ReadReadModel
import Testing

@testable import ReadReadUI

/// The post being read is rewritten underneath the pane: its poll by `PollRefresh`, its payload by
/// `StatusRefresh`. The pane has to show the new state, and agree with the row about the poll.
@Suite("Stored poll rendering")
@MainActor
struct StoredPollRenderingTests {

    /// A payload carrying a poll whose tallies differ from the columns', so it is unambiguous which
    /// one was read.
    private func payload(favourites: Int = 3) -> Data {
        Data("""
        {
            "id": "2001",
            "uri": "https://mastodon.social/users/a/statuses/2001",
            "created_at": "2026-09-01T09:00:00.000Z",
            "content": "<p>Which one?</p>",
            "visibility": "public", "sensitive": false, "spoiler_text": "",
            "media_attachments": [], "reblog": null,
            "in_reply_to_id": null, "in_reply_to_account_id": null,
            "url": "https://mastodon.social/@a/2001", "card": null,
            "poll": {
                "id": "P", "expires_at": null, "expired": false, "multiple": false,
                "votes_count": 1, "voters_count": 1,
                "options": [{"title": "a", "votes_count": 1}, {"title": "b", "votes_count": 0}]
            },
            "emojis": [], "tags": [], "mentions": [],
            "replies_count": 0, "reblogs_count": 0, "favourites_count": \(favourites),
            "edited_at": null, "language": "en",
            "account": {
                "id": "1", "username": "a", "acct": "a", "display_name": "Ada",
                "avatar": "https://files.example/a.png", "avatar_static": null,
                "url": "https://mastodon.social/@a", "bot": false, "emojis": []
            }
        }
        """.utf8)
    }

    private let current = StatusPoll(
        id: "P",
        options: [StatusPoll.Option(title: "a", votes: 30), StatusPoll.Option(title: "b", votes: 12)],
        votesCount: 42,
        isExpired: true
    )

    private func row(id: String, poll: StatusPoll?) -> CachedItem {
        let key = SortKey(millis: 1_700_000_000_000, id: id)
        return CachedItem(
            id: id,
            sourceID: "mastodon:acct:home",
            accountID: UUID(),
            kind: .status,
            title: "Which one?",
            excerpt: "Which one?",
            publishedAt: .now,
            sortKey: key,
            ingestKey: key,
            poll: poll,
            mastodonPayload: payload()
        )
    }

    @Test("The pane shows the poll from the columns, not the payload's first tallies")
    func paneReadsPollColumns() {
        let rendered = RenderableStatus(row(id: "s1", poll: current))

        #expect(rendered.poll == RenderablePoll(current))
    }

    /// A row whose poll columns were never examined still has the payload's poll.
    @Test("An unexamined row falls back to the payload's poll")
    func unexaminedRowUsesPayload() {
        let item = row(id: "s2", poll: nil)
        item.pollID = nil

        #expect(RenderableStatus(item).poll?.totalVotes == 1)
    }

    @Test("The cached post is rebuilt when its poll or payload is rewritten")
    func cacheFollowsRewrites() {
        let item = row(id: "s3", poll: nil)
        #expect(RenderableStatusCache.status(for: item).poll == nil)

        item.poll = current
        #expect(RenderableStatusCache.status(for: item).poll?.totalVotes == 42)

        item.mastodonPayload = payload(favourites: 99)
        #expect(RenderableStatusCache.status(for: item).favouriteCount == 99)
    }
}
