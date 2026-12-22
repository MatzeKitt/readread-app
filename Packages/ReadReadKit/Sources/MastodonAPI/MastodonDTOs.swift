import Foundation

// Wire types for the Mastodon REST API.
//
// Decoded with `.convertFromSnakeCase`, so property names mirror the JSON keys directly. That is
// why some read as `inReplyToId` rather than `inReplyToID`: these are boundary types, and matching
// the wire exactly is worth more here than Swift naming conventions, because a silently-unmatched
// key decodes as nil instead of failing.
//
// Nullability follows the documented entity definitions rather than being defensive: a field is
// optional here only where the API says it can be null.

/// A status — a post, or a boost wrapping one.
///
/// A `final class` rather than a struct because `reblog` makes the type recursive, and a class is
/// a plainer way to express that than boxing every status in an indirect wrapper. All properties
/// are `let`, so it is still a value in practice.
public final class MastodonStatus: Codable, Sendable {

    public let id: MastodonStatusID
    public let uri: String
    public let createdAt: Date
    public let account: MastodonAccount

    /// Sanitised HTML. Mastodon restricts this to a small tag set — `<p>`, `<br>`, `<a>`,
    /// `<span>` — which is what makes native rendering practical.
    public let content: String

    public let visibility: String
    public let sensitive: Bool

    /// Content-warning text. Empty rather than null when absent.
    public let spoilerText: String

    public let mediaAttachments: [MastodonMediaAttachment]

    /// The boosted status, when this status is a boost.
    ///
    /// A boost carries its *own* `id` and `createdAt` — the moment of boosting — while the content
    /// belongs to the inner status. Both matter: the timeline is ordered by the boost's time, but
    /// the body and author shown are the original's.
    public let reblog: MastodonStatus?

    public let inReplyToId: String?
    public let inReplyToAccountId: String?
    public let url: String?
    public let poll: MastodonPoll?
    public let card: MastodonPreviewCard?
    public let emojis: [MastodonCustomEmoji]
    public let tags: [MastodonTag]
    public let mentions: [MastodonMention]
    public let repliesCount: Int
    public let reblogsCount: Int
    public let favouritesCount: Int

    /// Whether the account whose token fetched this has favourited it, and whether it has boosted
    /// it.
    ///
    /// Documented as null on an unauthenticated request, which is why they are optional. Every
    /// fetch this app makes carries a token, so in practice these are the reader's own state — and
    /// they are what lets the timeline offer *Unlike* rather than a second Like.
    ///
    /// They belong to the account that asked. A post fetched by one account says nothing about
    /// whether another of the reader's accounts has favourited it, which is the limit acting as a
    /// different account runs into.
    public let favourited: Bool?
    public let reblogged: Bool?

    public let editedAt: Date?
    public let language: String?

    /// The post this one quotes, when it is a quote post (Mastodon 4.5 and later).
    ///
    /// Nil on an instance that predates quotes, and on every post that quotes nothing.
    public let quote: MastodonQuote?

    // MARK: Derived

    /// The status whose content should be displayed — the boosted one, if this is a boost.
    public var displayStatus: MastodonStatus { reblog ?? self }

    public var isBoost: Bool { reblog != nil }

    /// Who boosted, when this is a boost.
    public var boostedBy: MastodonAccount? { reblog == nil ? nil : account }
}

/// A quote post's link to the post it quotes.
///
/// The quoted post comes whole, inside the quoting one, so showing it costs no request. Only when
/// its author has allowed the quote, though: in every other ``state`` — still pending, refused,
/// revoked, deleted, or hidden by a block or a mute — ``quotedStatus`` is null, and the quoting post's
/// own "RE: <link>" paragraph is all there is to show.
public struct MastodonQuote: Codable, Sendable {

    /// `accepted`, `pending`, `rejected`, `revoked`, `deleted`, `unauthorized`, or one of the
    /// `blocked_…` and `muted_…` states. A string rather than an enum, so a state added by a later
    /// version decodes instead of failing the whole timeline page.
    public let state: String

    public let quotedStatus: MastodonStatus?

    /// The quoted post, when it may be shown.
    public var shownStatus: MastodonStatus? {
        state == "accepted" ? quotedStatus : nil
    }

    /// Whether the quoted author's instance has yet to approve the quote.
    ///
    /// The one state that is not an answer. A quote of a post on another instance starts here and
    /// usually turns `accepted` within seconds — minutes, when that instance is slow to reply.
    public var isPending: Bool { state == "pending" }
}

/// A status's conversation: what came before it, and what came after.
public struct MastodonStatusContext: Codable, Sendable {

    /// The chain up to the root, oldest first — so rendering them in order reads as a conversation
    /// arriving at the status being viewed.
    public let ancestors: [MastodonStatus]

    /// Replies, flattened. Mastodon returns the whole subtree in one array rather than a tree; the
    /// reply structure is recoverable from each status's `inReplyToId` where it matters.
    public let descendants: [MastodonStatus]

    public init(ancestors: [MastodonStatus], descendants: [MastodonStatus]) {
        self.ancestors = ancestors
        self.descendants = descendants
    }
}

public struct MastodonAccount: Codable, Sendable {

    public let id: String
    public let username: String

    /// `user` locally, `user@host` for a remote account. The form to show, since `username` alone
    /// is ambiguous across instances.
    public let acct: String

    public let displayName: String
    public let avatar: String

    /// Non-animated avatar, used when the viewer has asked to reduce motion.
    public let avatarStatic: String?

    public let url: String
    public let bot: Bool?
    public let emojis: [MastodonCustomEmoji]?

    /// The best label for this account: display name if set, otherwise the handle.
    ///
    /// Many accounts leave `display_name` empty, and a blank byline looks broken.
    public var bestDisplayName: String {
        displayName.isEmpty ? "@\(acct)" : displayName
    }

    public var avatarURLString: String {
        avatarStatic ?? avatar
    }
}

/// An account as its profile shows it: `GET /api/v1/accounts/:id`.
///
/// Its own type rather than more optionals on ``MastodonAccount``, which is embedded in every
/// status and stored with every post. The bio, the header picture and the counts are wanted only
/// when somebody opens the profile, and carrying them in each stored payload would be weight for
/// nothing.
public struct MastodonProfile: Codable, Sendable {

    public let id: String
    public let username: String

    /// `user` locally, `user@host` for a remote account — see ``MastodonAccount/acct``.
    public let acct: String

    public let displayName: String
    public let url: String

    /// The account's ActivityPub address, the same on every instance — the name another of the
    /// reader's accounts can find it by. Added in Mastodon 4.2, so nil on an older instance.
    public let uri: String?

    /// Sanitised HTML, in the same small tag set as a status's content.
    public let note: String

    public let avatar: String
    public let avatarStatic: String?

    /// The banner. Never null: an account without one is given the instance's own placeholder,
    /// which ``headerURLString`` filters out.
    public let header: String
    public let headerStatic: String?

    /// Follow requests need approval.
    public let locked: Bool?
    public let bot: Bool?

    public let createdAt: Date?
    public let followersCount: Int
    public let followingCount: Int
    public let statusesCount: Int

    /// The account has asked its instance not to list whom it follows and who follows it. The
    /// counts are still sent; the lists come back empty.
    public let hideCollections: Bool?

    public let emojis: [MastodonCustomEmoji]?
    public let fields: [Field]?

    /// One row of the profile's key–value table.
    public struct Field: Codable, Sendable {
        public let name: String

        /// HTML — usually a single link.
        public let value: String

        /// When the instance last confirmed the linked page links back to this account.
        ///
        /// Read as a string and only ever tested for presence: the instance writes it with a
        /// numeric offset (`…+00:00`) where every other timestamp in the API ends in `Z`, and an
        /// unparseable date would fail the whole profile over a checkmark.
        public let verifiedAt: String?

        public var isVerified: Bool { verifiedAt != nil }
    }

    public var bestDisplayName: String {
        displayName.isEmpty ? "@\(acct)" : displayName
    }

    public var avatarURLString: String {
        avatarStatic ?? avatar
    }

    /// The banner's address, or nil when the account has none.
    ///
    /// Mastodon answers "no banner" with a URL to a placeholder ending in `missing.png`, which is a
    /// flat grey rectangle — drawing it would be a loading state that never finishes.
    public var headerURLString: String? {
        let header = headerStatic ?? header
        guard !header.isEmpty, !header.hasSuffix("/missing.png") else { return nil }
        return header
    }

    /// Whether the account lives on a different instance from the one being asked.
    ///
    /// Matters for the follower lists: an instance only lists the accounts it knows about, so for a
    /// remote account they are a sample, while the counts are what the account's own server says.
    public var isRemote: Bool { acct.contains("@") }
}

public struct MastodonMediaAttachment: Codable, Sendable {

    public let id: String

    /// `unknown`, `image`, `gifv`, `video` or `audio`.
    public let type: String

    /// Null while the server is still processing the upload.
    public let url: String?

    public let previewUrl: String?
    public let remoteUrl: String?

    /// Alt text. Rendered as the accessibility label.
    public let description: String?

    /// BlurHash, for a placeholder whose colours match the image while it loads.
    public let blurhash: String?

    public let meta: MastodonAttachmentMeta?

    /// The URL worth loading for a grid thumbnail, preferring the scaled version.
    public var thumbnailURLString: String? {
        previewUrl ?? url ?? remoteUrl
    }

    public var fullURLString: String? {
        url ?? remoteUrl
    }
}

public struct MastodonAttachmentMeta: Codable, Sendable {

    public let original: MastodonAttachmentSize?
    public let small: MastodonAttachmentSize?

    /// Focal point for smart cropping, when the uploader set one.
    public let focus: MastodonAttachmentFocus?
}

public struct MastodonAttachmentSize: Codable, Sendable {
    public let width: Int?
    public let height: Int?

    /// Width over height. Used to reserve the right amount of space before the image loads, so
    /// the timeline does not jump as attachments arrive.
    public let aspect: Double?
}

public struct MastodonAttachmentFocus: Codable, Sendable {
    public let x: Double?
    public let y: Double?
}

public struct MastodonCustomEmoji: Codable, Sendable {
    public let shortcode: String
    public let url: String
    public let staticUrl: String?
    public let visibleInPicker: Bool?
}

public struct MastodonTag: Codable, Sendable {
    public let name: String
    public let url: String
}

public struct MastodonMention: Codable, Sendable {
    public let id: String
    public let username: String
    public let url: String
    public let acct: String
}

public struct MastodonPoll: Codable, Sendable {

    public let id: String
    public let expiresAt: Date?
    public let expired: Bool
    public let multiple: Bool
    public let votesCount: Int
    public let votersCount: Int?
    public let options: [Option]
    public let voted: Bool?
    public let ownVotes: [Int]?

    public struct Option: Codable, Sendable {
        public let title: String

        /// Null until the poll ends, when the server hides running tallies.
        public let votesCount: Int?
    }
}

public struct MastodonPreviewCard: Codable, Sendable {
    public let url: String
    public let title: String
    public let description: String
    public let type: String
    public let image: String?
    public let providerName: String?
}

/// One entry of `GET /api/v1/notifications`.
///
/// Only what the mentions and the likes-and-boosts walks read.
public struct MastodonNotification: Codable, Sendable {

    /// Opaque, and in the same length-then-lexical order as a status id — but its own sequence.
    /// It is what the walk pages and stops by; it is never a status id.
    public let id: MastodonStatusID

    /// `mention`, `favourite`, `reblog` and so on. A string rather than an enum, so a type added
    /// by a later version decodes instead of failing the whole page.
    public let type: String

    public let createdAt: Date

    /// Who caused it: the one who liked or boosted. For a mention, the post's own author, which
    /// the status already carries. Optional so a notification from an account that has since gone
    /// cannot fail the page it is on.
    public let account: MastodonAccount?

    /// The post that mentions the reader, or the reader's own post that was liked or boosted.
    /// Documented as present for all three; optional so a notification whose post has since gone
    /// cannot fail the page it is on.
    public let status: MastodonStatus?
}

/// Response of `GET /api/v2/search`.
///
/// Statuses and accounts are decoded; hashtags are not. Both uses are the same move: resolving a
/// post's URL, or an account's address, to whatever id the *acting* instance files it under —
/// which is the only way one account can act on something another account fetched.
public struct MastodonSearchResults: Decodable, Sendable {
    public let statuses: [MastodonStatus]

    /// Optional so a reply to a statuses-only search that leaves the key out still decodes.
    public let accounts: [MastodonAccount]?
}

/// Response of `POST /api/v1/apps`.
public struct MastodonApplication: Decodable, Sendable {

    public let id: String?
    public let name: String
    public let clientId: String
    public let clientSecret: String

    /// Added in 4.3. Older servers send only the deprecated singular `redirect_uri`.
    public let redirectUris: [String]?
    public let redirectUri: String?
}

/// Response of `GET /api/v1/statuses/:id/source`: a post as its author typed it.
public struct MastodonStatusSource: Codable, Sendable, Equatable {
    public let id: String
    public let text: String
    public let spoilerText: String

    public init(id: String, text: String, spoilerText: String) {
        self.id = id
        self.text = text
        self.spoilerText = spoilerText
    }
}

/// Response of `POST /oauth/token`.
public struct MastodonTokenResponse: Decodable, Sendable {

    public let accessToken: String
    public let tokenType: String
    public let scope: String

    /// Seconds since the epoch. Mastodon access tokens do not expire, so this is informational.
    public let createdAt: Double?
}

/// Response of `GET /api/v1/accounts/verify_credentials`.
public struct MastodonCredentialAccount: Decodable, Sendable {
    public let id: String
    public let username: String
    public let acct: String
    public let displayName: String
    public let avatar: String
    public let url: String
}

// MARK: - Decoding

public extension JSONEncoder {

    /// Encodes back into the API's own shape.
    ///
    /// Exists so a decoded status can be stored verbatim on `CachedItem.mastodonPayload` and
    /// decoded again by the detail view. The key and date strategies are the exact inverses of
    /// ``JSONDecoder/mastodon``; if they ever diverge, a stored payload becomes undecodable.
    static var mastodon: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(date))
        }
        return encoder
    }
}

public extension JSONDecoder {

    /// A decoder configured for the Mastodon API.
    static var mastodon: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .custom { decoder in
            let raw = try decoder.singleValueContainer().decode(String.self)
            guard let date = MastodonDate.parse(raw) else {
                throw DecodingError.dataCorrupted(
                    .init(codingPath: decoder.codingPath, debugDescription: "Unparseable date '\(raw)'")
                )
            }
            return date
        }
        return decoder
    }
}

/// Parses the timestamp formats the API actually emits.
///
/// The documented example is `2019-12-08T03:48:33.901Z` — ISO 8601 **with fractional seconds**,
/// which `JSONDecoder.DateDecodingStrategy.iso8601` rejects outright. Other implementations and
/// some endpoints omit the fraction, and `Poll.expires_at` has been seen with an offset rather than
/// `Z`. Trying each in turn is the only thing that works across all of them.
enum MastodonDate {

    // `Date.ISO8601FormatStyle` rather than `ISO8601DateFormatter`: the formatter is a
    // non-`Sendable` class, so caching one in a `static let` is not concurrency-safe, and creating
    // one per date would allocate twice for every timestamp in every page. The format style is a
    // value type and `Sendable`, so it can simply be a constant.
    private static let withFractionalSeconds = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let withoutFractionalSeconds = Date.ISO8601FormatStyle()

    static func parse(_ raw: String) -> Date? {
        // Fractional first: it is what the documented format uses, so it is the common case.
        if let date = try? withFractionalSeconds.parse(raw) { return date }
        if let date = try? withoutFractionalSeconds.parse(raw) { return date }
        return parseDateOnly(raw)
    }

    /// Parses a bare `yyyy-MM-dd`, which some implementations use for `Poll.expires_at`.
    ///
    /// Hand-rolled rather than reaching for a `DateFormatter`, which has the same `Sendable`
    /// problem. Worth handling at all because the decoder treats an unparseable date as a hard
    /// failure, so one odd poll timestamp would otherwise reject the entire status containing it.
    private static func parseDateOnly(_ raw: String) -> Date? {
        let parts = raw.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3,
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
              (1...12).contains(month), (1...31).contains(day)
        else { return nil }

        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.timeZone = TimeZone(secondsFromGMT: 0)

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar.date(from: components)
    }
}
