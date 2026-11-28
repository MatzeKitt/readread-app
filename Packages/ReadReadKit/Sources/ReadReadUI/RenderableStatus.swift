import Foundation
import MastodonAPI
import ReadReadModel
import ReadReadSupport

/// One status, in the shape the views render.
///
/// Exists because a thread mixes two sources: the post being read comes from the **store**, as a
/// `CachedItem`, while the posts around it come straight from the **network**, as `MastodonStatus`.
/// Rendering each from its own type would mean two status views that must be kept looking
/// identical — and the first thing to drift would be the content warning, which is the one thing
/// that must not.
struct RenderableStatus: Identifiable, Sendable {

    var id: String
    var authorName: String

    /// `user@host`, shown under the display name. Nil for a status assembled from the store, which
    /// does not keep the handle separately.
    var authorHandle: String?

    /// The author's account id on the instance this status was fetched from — which is all an id
    /// means; see ``ProfileReference``. Nil for a status assembled from the store without a payload.
    var authorID: String?

    var avatarURLString: String?
    var contentHTML: String

    /// Plain-text fallback, used when the HTML will not parse.
    var plainText: String

    var createdAt: Date
    var url: URL?
    var attachments: [Attachment]

    /// The author marked the media as sensitive.
    var isSensitive: Bool

    /// The content warning. Empty when there is none.
    var spoilerText: String

    /// Who boosted this into the timeline, when it arrived as a boost.
    var boostedBy: String?

    var replyCount: Int
    var reblogCount: Int
    var favouriteCount: Int

    /// Whether the reader's own account has favourited or boosted this.
    ///
    /// Carried so that every card in a conversation can show it, not only the post being read: the
    /// ancestors and replies come straight off the network, where Mastodon answers an authenticated
    /// request with the asking account's state on every status it returns. There is no column for
    /// those — they are never stored — so this is the only place they could come from.
    ///
    /// Defaulted, because the memberwise initialiser is also used for a row with no payload, where
    /// the answer comes from the store instead.
    var isFavourited: Bool = false
    var isReblogged: Bool = false

    /// Whether the post has a content warning, which the pane prints under it.
    var hasContentWarning: Bool { !spoilerText.isEmpty }

    var isReply: Bool

    /// The attached poll, when there is one.
    var poll: RenderablePoll?

    /// The preview of the link the post points at, when the instance built one.
    ///
    /// The same card the timeline row draws — see ``LinkCard``, which is Mastodon's own
    /// `PreviewCard`, resolved by the instance from the target page's oEmbed endpoint or its
    /// OpenGraph tags. Carried here rather than read from the store's columns at the point of
    /// display, because half the cards in a thread belong to posts that were never stored: the
    /// ancestors and replies come straight off the network, and there is no row to read.
    var linkCard: LinkCard?

    /// Custom emoji used in the content and the display name, keyed by shortcode.
    var emojis: [String: URL]

    /// The accounts the post mentions, keyed by the profile address its text links them with —
    /// so tapping a mention can open the profile here rather than the instance's web page.
    var mentionedProfiles: [String: ProfileReference] = [:]

    /// Whether the status's own id on its instance is recoverable.
    ///
    /// False for a row with no stored payload — an item from an older build, or one whose payload
    /// will not decode. Without the id there is no conversation to ask for, so the affordance has
    /// to be hidden rather than offered and then failing.
    var canLoadConversation: Bool

    /// Whether it is worth offering to load the conversation.
    ///
    /// A post with no replies and no parent has no thread, and offering one would be a button that
    /// does nothing.
    var hasConversation: Bool { canLoadConversation && (replyCount > 0 || isReply) }

    /// Whose profile tapping the author opens, when the status says.
    var authorProfile: ProfileReference? {
        guard let authorID, let authorHandle else { return nil }
        return ProfileReference(
            id: authorID,
            name: authorName,
            handle: authorHandle,
            avatarURLString: avatarURLString
        )
    }
}

/// The post being read, decoded once instead of once per redraw.
///
/// ``RenderableStatus/init(_:)-(CachedItem)`` decodes the stored Mastodon payload, and its own
/// documentation says the decode "happens once, for the one post being read". It did not: the
/// reading pane reached it through a computed property, so a full `JSONDecoder` pass over the
/// status ran on every body evaluation — twice, in fact, once for the card and once for the
/// navigation title — and the pane re-evaluates whenever the conversation loads, whenever a text
/// size preference moves, and whenever it is re-laid out.
///
/// One entry, because there is one post being read. The other posts in a thread arrive from the
/// network already in this shape and never come through here.
///
/// Keyed on the item's id, its payload and its poll, because the post on screen is rewritten
/// underneath it: opening a post fetches it again (`StatusRefresh`), and the refresh updates its
/// poll. Comparing the payload is a byte comparison, far cheaper than the decode it saves — and
/// reading it here is also what makes the pane redraw when it changes.
@MainActor
enum RenderableStatusCache {

    private static var cachedID: String?
    private static var cachedPayload: Data?
    private static var cachedPoll: StatusPoll?
    private static var cached: RenderableStatus?

    private static var cachedParentID: String?
    private static var cachedParent: RenderableStatus?

    static func status(for item: CachedItem) -> RenderableStatus {
        let payload = item.mastodonPayload
        let poll = item.poll
        if let cached, cachedID == item.id, cachedPayload == payload, cachedPoll == poll { return cached }

        let status = RenderableStatus(item)
        cachedID = item.id
        cachedPayload = payload
        cachedPoll = poll
        cached = status
        return status
    }

    /// The post the one being read replies to or quotes, from the copy ingest stored beside it.
    ///
    /// Cached for the same reason as ``status(for:)`` — it is a decode, and the pane asks on every
    /// body evaluation — and keyed by the *reply's* id, because the reply is what the pane is
    /// showing. Nil when the post is not a reply, or its parent was not found.
    static func parent(for item: CachedItem) -> RenderableStatus? {
        // Not cached while there is nothing to decode: the backfill can fill the payload in while
        // the post is on screen, and a cached nil would hide the parent until another post had
        // been opened in between.
        guard let data = item.replyParentPayload else { return nil }
        if cachedParentID == item.id { return cachedParent }

        let parent = (try? JSONDecoder.mastodon.decode(MastodonStatus.self, from: data))
            .map { RenderableStatus($0) }
        cachedParentID = item.id
        cachedParent = parent
        return parent
    }
}

extension RenderableStatus {

    /// From the store.
    ///
    /// The richest fields — the poll, the custom emoji, the mention list — have no column on
    /// `CachedItem`, so they are recovered from the stored payload when it is there. That decode
    /// happens once, for the one post being read, which is why it is acceptable here and not in a
    /// timeline row. The few things the list needs per row *are* columns, and the branch below
    /// falls back to them.
    init(_ item: CachedItem) {
        let status = item.mastodonPayload.flatMap { data in
            try? JSONDecoder.mastodon.decode(MastodonStatus.self, from: data)
        }

        if let status {
            self.init(status, boostedBy: status.boostedBy?.bestDisplayName)
            // The store's own id, not the status's: this is what the timeline selects by, and a
            // mismatch would break scrolling to the focused post.
            id = item.id
            // The quoted post is drawn above, so the "RE: <link>" line written for apps that cannot
            // draw it goes. Only here, for the stored post: a post in a loaded thread has no quote
            // card, and its line is the only way to the post it quotes.
            if item.replyParentIsQuote {
                contentHTML = QuoteFallback.removing(from: contentHTML)
                plainText = HTMLText.plainText(from: contentHTML)
            }
            // From the columns once they have been examined, which is where `PollRefresh` writes
            // the current results — the payload keeps the ones from when the post arrived. So the
            // pane and the row show the same tallies.
            if item.pollID != nil {
                poll = item.poll.map(RenderablePoll.init)
            }
            return
        }

        // No payload — an older row, or an article misrouted here. Everything below is what the
        // store keeps for any item, so the post still renders rather than showing a blank pane.
        //
        // Delegating to the memberwise initialiser rather than assigning the fields one by one:
        // Swift will not let one branch of an initialiser delegate while another assigns members.
        self.init(
            id: item.id,
            authorName: item.authorName ?? String(localized: "Unknown"),
            authorHandle: nil,
            authorID: nil,
            avatarURLString: item.iconURLString,
            contentHTML: item.contentHTML,
            plainText: item.excerpt,
            createdAt: item.publishedAt,
            url: item.url,
            attachments: item.attachments,
            isSensitive: false,
            spoilerText: "",
            // From the column, which is the one richer field a payload-less row can still answer:
            // it is stored for the timeline, so the reading pane may as well agree with the row
            // the reader tapped rather than dropping the attribution on the way in.
            boostedBy: item.boostedByName.flatMap { $0.isEmpty ? nil : $0 },
            replyCount: item.replyCount,
            reblogCount: item.reblogCount,
            favouriteCount: item.favouriteCount,
            isFavourited: item.isFavourited ?? false,
            isReblogged: item.isReblogged ?? false,
            isReply: item.inReplyToStatusID != nil,
            // From the columns, like the boost attribution above and the card below.
            poll: item.poll.map(RenderablePoll.init),
            // From the columns, like the boost attribution above: `StatusBackfill` fills these in
            // for posts that predate them, so a payload-less row can still show its card.
            linkCard: item.linkCard,
            emojis: [:],
            canLoadConversation: false
        )
    }

    /// From the network.
    init(_ status: MastodonStatus, boostedBy: String? = nil) {
        let display = status.displayStatus

        id = display.id.rawValue
        authorName = display.account.bestDisplayName
        authorHandle = display.account.acct
        authorID = display.account.id
        avatarURLString = display.account.avatarURLString
        contentHTML = display.content
        plainText = HTMLText.plainText(from: display.content)
        createdAt = display.createdAt
        // Written as one initialiser rather than `(a ?? b).flatMap(URL.init)`: that form made the
        // compiler promote its way to `Optional.flatMap`, which left the `uri` fallback dead —
        // a status without a `url` had no "open in browser" link despite carrying a usable `uri`.
        url = URL(string: display.url ?? display.uri)
        attachments = display.mediaAttachments.compactMap(Attachment.init(mastodon:))
        isSensitive = display.sensitive
        spoilerText = display.spoilerText
        self.boostedBy = boostedBy ?? status.boostedBy?.bestDisplayName
        // From the displayed status: a boost wrapper's own counts are always zero.
        replyCount = display.repliesCount
        reblogCount = display.reblogsCount
        favouriteCount = display.favouritesCount
        // Nil where the instance omitted them, which for this app means a payload stored before
        // they were read rather than an unauthenticated request. False is the safe reading: it
        // offers Like on a post that may already be liked, which the server absorbs as a no-op.
        isFavourited = display.favourited ?? false
        isReblogged = display.reblogged ?? false
        isReply = display.inReplyToId != nil
        canLoadConversation = true
        poll = MastodonIngestPlanner.poll(from: display.poll).map(RenderablePoll.init)
        // From the *displayed* status, so a boost shows the card of the post it carries rather
        // than the wrapper's — the wrapper has none. The ingest planner reads it the same way.
        linkCard = MastodonIngestPlanner.linkCard(from: display.card)
        // The account's emoji as well as the status's: a display name is where custom emoji turn
        // up most, and Mastodon lists those on the account rather than on the post.
        emojis = Self.emojiURLs(display.emojis + (display.account.emojis ?? []))
        mentionedProfiles = Dictionary(
            display.mentions.map { ($0.url, ProfileReference($0)) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    /// Custom emoji keyed by shortcode, skipping any whose URL will not parse.
    private static func emojiURLs(_ emojis: [MastodonCustomEmoji]) -> [String: URL] {
        var result: [String: URL] = [:]
        for emoji in emojis {
            // The animated `url` rather than `staticUrl`: a still frame is the fallback the
            // reduce-motion setting should choose, not the default everyone gets.
            guard let url = URL(string: emoji.url) else { continue }
            result[emoji.shortcode] = url
        }
        return result
    }
}

extension Attachment {

    /// Maps a Mastodon attachment, skipping one the server is still processing.
    ///
    /// Delegates to the ingest planner's mapping rather than repeating it, so a thread's media
    /// renders exactly like the stored post's — including the preview URL, which the copy that
    /// used to live here did not carry.
    init?(mastodon media: MastodonMediaAttachment) {
        guard let mapped = MastodonIngestPlanner.attachment(from: media) else { return nil }
        self = mapped
    }
}

/// A poll, as this app can show it.
///
/// Results only. ReadRead never writes to any server it reads from, so there is no voting here —
/// which also means the shape is simpler than Mastodon's: no own-votes, no ballot state, just what
/// the poll currently says.
struct RenderablePoll: Sendable, Equatable, Identifiable {

    struct Option: Sendable, Equatable, Identifiable {
        var id: Int
        var title: String

        /// Nil while the poll is running on an instance that hides running tallies, which is the
        /// default. Distinct from zero: "not saying" and "nobody" are different answers.
        var votes: Int?
    }

    var id: String
    var options: [Option]
    var totalVotes: Int
    var isExpired: Bool
    var allowsMultiple: Bool
    var expiresAt: Date?

    /// Whether any tally is being shown at all.
    var showsResults: Bool { options.contains { $0.votes != nil } }

    /// An option's share of the vote, or nil when there is nothing to show.
    ///
    /// Divides by the largest option rather than by the total: in a multiple-choice poll the
    /// options sum to more than `totalVotes`, and using the total there produces bars wider than
    /// the row they sit in.
    func share(of option: Option) -> Double? {
        guard let votes = option.votes else { return nil }
        let ceiling = allowsMultiple
            ? (options.compactMap(\.votes).max() ?? 0)
            : totalVotes
        guard ceiling > 0 else { return 0 }
        return min(1, Double(votes) / Double(ceiling))
    }

    /// An option's percentage of the total, for the label beside it.
    func percentage(of option: Option) -> Double? {
        guard let votes = option.votes, totalVotes > 0 else { return option.votes == nil ? nil : 0 }
        return Double(votes) / Double(totalVotes)
    }

    /// Whether the poll is over, as far as can be told without asking the server again.
    ///
    /// Not only ``isExpired``. That is the server's answer at fetch time, and the list keeps a row
    /// long after it was fetched — a poll that closed since would otherwise say it "ends 3 hours
    /// ago".
    func hasEnded(at date: Date = .now) -> Bool {
        if isExpired { return true }
        guard let expiresAt else { return false }
        return expiresAt <= date
    }

    /// From the store's shape, which is also what a network status is mapped to first — see
    /// `MastodonIngestPlanner.poll(from:)` — so the row and the reading pane read one mapping.
    init(_ poll: StatusPoll) {
        id = poll.id
        options = poll.options.enumerated().map { index, option in
            Option(id: index, title: option.title, votes: option.votes)
        }
        totalVotes = poll.votesCount
        isExpired = poll.isExpired
        allowsMultiple = poll.allowsMultiple
        expiresAt = poll.expiresAt
    }
}
