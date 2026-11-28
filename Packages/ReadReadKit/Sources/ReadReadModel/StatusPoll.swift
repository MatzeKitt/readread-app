import Foundation

/// A post's poll, as of the last time the post was fetched.
///
/// A plain value, denormalised onto ``CachedItem`` as columns and rebuilt on read, for the reason
/// ``LinkCard`` is: the timeline draws a poll on every row that has one, and a row must not run a
/// `JSONDecoder` over the stored status to draw itself.
///
/// Results only, like the rest of the app: ReadRead never votes, so the ballot state Mastodon
/// sends with a poll — own votes, whether this account voted — is not kept.
public struct StatusPoll: Hashable, Sendable, Codable {

    public struct Option: Hashable, Sendable, Codable {

        public var title: String

        /// Nil while the poll is running on an instance that hides running tallies, which is the
        /// Mastodon default. Distinct from zero: "not saying" and "nobody" are different answers.
        public var votes: Int?

        public init(title: String, votes: Int? = nil) {
            self.title = title
            self.votes = votes
        }
    }

    /// The poll's id on the instance it was fetched from. Never empty: an empty id is what
    /// ``CachedItem/pollID`` stores for *examined, no poll*.
    public var id: String
    public var options: [Option]
    public var votesCount: Int
    public var isExpired: Bool
    public var allowsMultiple: Bool
    public var expiresAt: Date?

    public init(
        id: String,
        options: [Option],
        votesCount: Int,
        isExpired: Bool = false,
        allowsMultiple: Bool = false,
        expiresAt: Date? = nil
    ) {
        self.id = id
        self.options = options
        self.votesCount = votesCount
        self.isExpired = isExpired
        self.allowsMultiple = allowsMultiple
        self.expiresAt = expiresAt
    }
}
