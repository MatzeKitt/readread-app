import Foundation
import ReadReadSupport

public enum MastodonError: Error, Sendable {

    case invalidInstanceURL(String)

    /// The instance rejected the token. Mastodon tokens do not expire, so this means revoked —
    /// the user signed the app out from the instance's own settings — and re-authorisation is the
    /// only fix. There is nothing to refresh.
    case tokenRevoked

    /// The body was not the expected JSON, which usually means the host is not a Mastodon-compatible
    /// instance at all.
    case unexpectedResponse(String)

    /// The OAuth callback came back without a code, or with a mismatched `state`.
    case authorizationFailed(String)

    /// The instance accepted the token but refused the write.
    ///
    /// Kept apart from ``tokenRevoked`` because the fix is different and the two arrive as the same
    /// family of status code. A 401 means the token is gone; a 403 on a favourite or a boost almost
    /// always means the token predates this app asking for `write:` scopes, and signing in to the
    /// account again is what fixes it. Reporting that as "revoked" would send the reader looking
    /// for a sign-out they never performed.
    case writeNotAuthorized

    /// The instance accepted the token but would not list its notifications.
    ///
    /// The read-side twin of ``writeNotAuthorized``: a 403 from the notifications endpoint means
    /// the token predates this app asking for `read:notifications`, and signing in to the account
    /// again is what fixes it. Kept apart from ``tokenRevoked`` for the same reason — the home
    /// timeline still loads with that token, so calling it revoked would be untrue.
    case notificationsNotAuthorized

    /// The acting instance has never heard of this post.
    ///
    /// Only reachable when acting as an account other than the one the post arrived in: the post
    /// is resolved by URL on the other instance, and an instance that has not federated it — or
    /// that blocks the origin — returns nothing to act on.
    case statusNotFound

    /// The instance understood the request and refused what it said.
    ///
    /// A 422, which for a post means the instance's own rules: over its character limit, an empty
    /// body, a visibility it does not allow, a poll it will not accept. Distinct from
    /// ``writeNotAuthorized`` because nothing about signing in again would help — the reader has to
    /// change what they wrote.
    case rejected
}

/// How widely a post is shown.
///
/// Its own type rather than the raw string, because the one rule worth enforcing is a comparison
/// between two of them: **a reply must never be more visible than the post it answers.** Replying
/// publicly to a followers-only post republishes the fact that the post exists, to an audience its
/// author deliberately excluded — and the reply quotes it by being attached to it.
public enum MastodonVisibility: String, Codable, Sendable, CaseIterable {

    /// Public timelines, anywhere.
    case `public`

    /// Visible to anyone with the link, but kept out of the public timelines.
    case unlisted

    /// Followers only.
    case `private`

    /// Only the people mentioned.
    case direct

    /// How far this reaches, for comparison only. Larger is wider.
    ///
    /// Not `Comparable`: the numbers are an ordering of audiences, not a scale, and nothing should
    /// be tempted to do arithmetic on them.
    var reach: Int {
        switch self {
        case .public: 3
        case .unlisted: 2
        case .private: 1
        case .direct: 0
        }
    }

    /// What a reply to a post of this visibility may be sent as.
    ///
    /// Ordered widest first, so the picker reads the way the composer's own default sits at the
    /// top. The parent's own visibility is always in the list, so there is always something to
    /// choose — and it is always the default; see ``defaultForReply(to:)``.
    public static func allowedForReply(to parent: MastodonVisibility) -> [MastodonVisibility] {
        allCases
            .filter { $0.reach <= parent.reach }
            .sorted { $0.reach > $1.reach }
    }

    /// What a reply starts out as.
    ///
    /// The parent's own visibility, which is both the safe answer and the expected one: answering a
    /// followers-only post should stay among followers without the reader having to notice, and
    /// answering a public post publicly is what a public conversation is.
    public static func defaultForReply(to parent: MastodonVisibility) -> MastodonVisibility {
        parent
    }

    /// Reads a status's `visibility` string, defaulting to the narrowest sensible answer.
    ///
    /// An unknown value defaults to ``private`` rather than to `public`, because a visibility this
    /// build does not recognise is one an instance has added — and guessing wide on something
    /// unknown is how a reply escapes the audience its parent had.
    public init(statusValue: String) {
        self = MastodonVisibility(rawValue: statusValue) ?? .private
    }
}

/// How the acting account stands towards another account.
///
/// Only the fields this app acts on: muting, and following. The endpoint returns a great deal more —
/// blocking, notes, domain blocks — and decoding what is never read would make the type look like a
/// surface the app has, which it does not.
///
/// Every flag is documented as always present; each is optional so an instance that omits one
/// cannot fail the decode of a request that otherwise succeeded.
public struct MastodonRelationship: Codable, Sendable {

    public let id: String

    public let muting: Bool?

    /// The acting account follows this one.
    public let following: Bool?

    /// The acting account has asked to follow, and the account — which approves its followers —
    /// has not answered yet.
    public let requested: Bool?

    /// This account follows the acting one.
    public let followedBy: Bool?
}

/// One page of a timeline, plus where to continue.
public struct MastodonTimelinePage: Sendable {

    public var statuses: [MastodonStatus]

    /// The `max_id` to pass for the next (older) page, taken from the `Link` header.
    ///
    /// Nil means the server offered no `next` link, which is how it says there is nothing older.
    public var nextMaxID: String?

    public init(statuses: [MastodonStatus], nextMaxID: String?) {
        self.statuses = statuses
        self.nextMaxID = nextMaxID
    }
}

/// One page of notifications, plus where to continue.
public struct MastodonNotificationPage: Sendable {

    public var notifications: [MastodonNotification]

    /// The `max_id` for the next (older) page — a notification id, not a status id. Nil means
    /// there is nothing older.
    public var nextMaxID: String?

    public init(notifications: [MastodonNotification], nextMaxID: String?) {
        self.notifications = notifications
        self.nextMaxID = nextMaxID
    }
}

/// One page of an account list — followers or following — plus where to continue.
public struct MastodonAccountPage: Sendable {

    public var accounts: [MastodonAccount]

    /// The `max_id` for the next page, from the `Link` header. Not an account id: the server pages
    /// these lists by the follow relationship's own id, which is why it can only come from the
    /// header. Nil means there is nothing further.
    public var nextMaxID: String?

    public init(accounts: [MastodonAccount], nextMaxID: String?) {
        self.accounts = accounts
        self.nextMaxID = nextMaxID
    }
}

/// A client for one Mastodon instance.
///
/// An actor because it holds the access token, which is replaced when the user re-authorises.
public actor MastodonClient {

    /// The largest page the API allows for a timeline. Documented as 40; asking for more is
    /// silently clamped, so requesting exactly 40 is what minimises round trips.
    public static let maxTimelineLimit = 40

    private let instanceURL: URL
    private let http: HTTPClient
    private var accessToken: String?

    public init(instanceURL: URL, accessToken: String?, http: HTTPClient = HTTPClient()) {
        self.instanceURL = instanceURL
        self.accessToken = accessToken
        self.http = http
    }

    public func setAccessToken(_ token: String?) {
        accessToken = token
    }

    // MARK: - Endpoints

    /// Confirms the token works and returns who it belongs to.
    public func verifyCredentials() async throws -> MastodonCredentialAccount {
        try await get("api/v1/accounts/verify_credentials", query: [], as: MastodonCredentialAccount.self)
    }

    /// Fetches one page of the home timeline, newest first.
    ///
    /// - Parameter maxID: Return statuses older than this id. Nil starts at the newest.
    public func homeTimeline(
        limit: Int = maxTimelineLimit,
        maxID: String? = nil
    ) async throws -> MastodonTimelinePage {
        var query = [URLQueryItem(name: "limit", value: String(min(limit, Self.maxTimelineLimit)))]
        if let maxID, !maxID.isEmpty {
            query.append(URLQueryItem(name: "max_id", value: maxID))
        }

        let reply = try await authorizedReply(for: try request(path: "api/v1/timelines/home", query: query))

        // A 206 means the home feed is still being regenerated. The body is a valid partial
        // timeline, so it is used — but it must not be treated as the end of the stream, or the
        // walk would stop early and mark the run complete against an incomplete answer.
        let statuses: [MastodonStatus]
        do {
            statuses = try JSONDecoder.mastodon.decode([MastodonStatus].self, from: reply.data)
        } catch let error as DecodingError {
            throw MastodonError.unexpectedResponse(String(describing: error))
        }

        return MastodonTimelinePage(
            statuses: statuses,
            nextMaxID: Self.maxID(fromLinkHeader: reply.header("Link"))
        )
    }

    /// Fetches one page of the notifications that mention this account, newest first.
    ///
    /// `GET /api/v1/notifications?types[]=mention`. The only place a reply from someone the reader
    /// does not follow reaches them at all: the home timeline carries replies from followed
    /// accounts only, and there is no timeline of "replies to me".
    ///
    /// Filtered to mentions by the server, and again by type by the caller — an instance older
    /// than `types[]` (3.5) ignores the parameter and answers with every kind.
    ///
    /// - Parameter maxID: A **notification** id. Nil starts at the newest.
    /// - Throws: ``MastodonError/notificationsNotAuthorized`` when the token was granted without
    ///   `read:notifications`.
    public func mentionNotifications(
        limit: Int = maxTimelineLimit,
        maxID: String? = nil
    ) async throws -> MastodonNotificationPage {
        try await notifications(types: ["mention"], limit: limit, maxID: maxID)
    }

    /// Fetches one page of the notifications for likes and boosts of this account's posts, newest
    /// first.
    ///
    /// `GET /api/v1/notifications?types[]=favourite&types[]=reblog`. Filtered again by type by the
    /// caller, for the same reason as ``mentionNotifications(limit:maxID:)``.
    ///
    /// - Parameter maxID: A **notification** id. Nil starts at the newest.
    /// - Throws: ``MastodonError/notificationsNotAuthorized`` when the token was granted without
    ///   `read:notifications`.
    public func interactionNotifications(
        limit: Int = maxTimelineLimit,
        maxID: String? = nil
    ) async throws -> MastodonNotificationPage {
        try await notifications(types: ["favourite", "reblog"], limit: limit, maxID: maxID)
    }

    /// One page of `GET /api/v1/notifications`, of the given types.
    private func notifications(
        types: [String],
        limit: Int,
        maxID: String?
    ) async throws -> MastodonNotificationPage {
        var query = types.map { URLQueryItem(name: "types[]", value: $0) }
        query.append(URLQueryItem(name: "limit", value: String(min(limit, Self.maxTimelineLimit))))
        if let maxID, !maxID.isEmpty {
            query.append(URLQueryItem(name: "max_id", value: maxID))
        }

        let reply = try await authorizedReply(
            for: try request(path: "api/v1/notifications", query: query),
            forbidden: .notificationsNotAuthorized
        )

        let notifications: [MastodonNotification]
        do {
            notifications = try JSONDecoder.mastodon.decode([MastodonNotification].self, from: reply.data)
        } catch let error as DecodingError {
            throw MastodonError.unexpectedResponse(String(describing: error))
        }

        return MastodonNotificationPage(
            notifications: notifications,
            nextMaxID: Self.maxID(fromLinkHeader: reply.header("Link"))
        )
    }

    /// Fetches the conversation a status belongs to.
    ///
    /// `GET /api/v1/statuses/:id/context` returns everything above it (`ancestors`, oldest first)
    /// and everything below (`descendants`). Fetched on demand rather than at ingest, and never
    /// stored: a thread grows after the post is written, so a copy taken during the walk would be
    /// stale by the time anyone opened it — and ingesting one would mean fetching a context per
    /// status, turning a single timeline request into forty.
    ///
    /// The id must be the **displayed** status's, not a boost wrapper's: a boost has no
    /// conversation of its own, and asking for its context returns an empty one.
    public func context(of statusID: MastodonStatusID) async throws -> MastodonStatusContext {
        try await get(
            "api/v1/statuses/\(statusID.rawValue)/context",
            query: [],
            as: MastodonStatusContext.self
        )
    }

    /// Fetches one status by its id on this instance.
    ///
    /// `GET /api/v1/statuses/:id`. What a reply's parent is fetched with: one status rather than a
    /// whole context, because the row shows the post being answered and nothing further up.
    ///
    /// - Returns: Nil when the instance answers 404 or 410, which is how it says the post was
    ///   deleted or that this account is not allowed to see it — a fact about the post, and not a
    ///   failure worth retrying. Every other error is thrown.
    public func status(_ id: MastodonStatusID) async throws -> MastodonStatus? {
        do {
            return try await get("api/v1/statuses/\(id.rawValue)", query: [], as: MastodonStatus.self)
        } catch let error as HTTPError {
            if case .status(let code, _) = error, code == 404 || code == 410 {
                return nil
            }
            throw error
        }
    }

    /// Fetches a poll's current results.
    ///
    /// `GET /api/v1/polls/:id`, with the id the poll has on this instance. What keeps a stored
    /// poll's tallies current: the timeline walk never fetches a stored post again — see
    /// `PollRefresh`.
    ///
    /// - Returns: Nil when the instance answers 404 or 410: the post was deleted, or this account
    ///   may no longer see it. Every other error is thrown.
    public func poll(_ id: String) async throws -> MastodonPoll? {
        do {
            return try await get("api/v1/polls/\(id)", query: [], as: MastodonPoll.self)
        } catch let error as HTTPError {
            if case .status(let code, _) = error, code == 404 || code == 410 {
                return nil
            }
            throw error
        }
    }

    // MARK: - Profiles

    /// The largest page the API allows for an account list. Twice a timeline's.
    public static let maxAccountListLimit = 80

    /// Fetches an account's profile.
    ///
    /// - Parameter id: The account's id **on this instance**, as for ``mute(_:notifications:)``.
    public func profile(_ id: String) async throws -> MastodonProfile {
        try await get("api/v1/accounts/\(id)", query: [], as: MastodonProfile.self)
    }

    /// Fetches one page of an account's posts, newest first.
    ///
    /// `GET /api/v1/accounts/:id/statuses`. Boosts are included and replies are not, which is what
    /// Mastodon's own profile shows under Posts: a profile is read to find out what someone says,
    /// and their half of other people's conversations reads as non sequiturs out of context.
    ///
    /// For a remote account this is what the asking instance holds, which can be fewer posts than
    /// the count says.
    public func accountStatuses(
        _ id: String,
        limit: Int = maxTimelineLimit,
        maxID: String? = nil
    ) async throws -> MastodonTimelinePage {
        var query = [
            URLQueryItem(name: "exclude_replies", value: "true"),
            URLQueryItem(name: "limit", value: String(min(limit, Self.maxTimelineLimit))),
        ]
        if let maxID, !maxID.isEmpty {
            query.append(URLQueryItem(name: "max_id", value: maxID))
        }

        let (statuses, next) = try await page(
            "api/v1/accounts/\(id)/statuses",
            query: query,
            as: [MastodonStatus].self
        )
        return MastodonTimelinePage(statuses: statuses, nextMaxID: next)
    }

    /// Fetches one page of the accounts following this one.
    public func followers(
        of id: String,
        limit: Int = maxAccountListLimit,
        maxID: String? = nil
    ) async throws -> MastodonAccountPage {
        try await accountList("api/v1/accounts/\(id)/followers", limit: limit, maxID: maxID)
    }

    /// Fetches one page of the accounts this one follows.
    public func following(
        of id: String,
        limit: Int = maxAccountListLimit,
        maxID: String? = nil
    ) async throws -> MastodonAccountPage {
        try await accountList("api/v1/accounts/\(id)/following", limit: limit, maxID: maxID)
    }

    /// Fetches an account's pinned posts.
    ///
    /// Not paged: an account can pin only a handful, and the instance returns them all at once. For
    /// a remote account, only the pins the asking instance has fetched.
    public func pinnedStatuses(_ id: String) async throws -> [MastodonStatus] {
        try await get(
            "api/v1/accounts/\(id)/statuses",
            query: [URLQueryItem(name: "pinned", value: "true")],
            as: [MastodonStatus].self
        )
    }

    /// How the acting account stands towards another one, or nil if the instance says nothing.
    ///
    /// `GET /api/v1/accounts/relationships` needs `read:follows`, which was added to the scopes
    /// together with following. A token granted before that answers 403, reported as
    /// ``MastodonError/writeNotAuthorized``: it is the read half of the same missing grant, and the
    /// fix is the same re-authorisation.
    public func relationship(with id: String) async throws -> MastodonRelationship? {
        let reply = try await authorizedReply(
            for: try request(path: "api/v1/accounts/relationships", query: [URLQueryItem(name: "id[]", value: id)]),
            forbidden: .writeNotAuthorized
        )
        do {
            return try JSONDecoder.mastodon.decode([MastodonRelationship].self, from: reply.data)
                .first { $0.id == id }
        } catch let error as DecodingError {
            throw MastodonError.unexpectedResponse(String(describing: error))
        }
    }

    /// Follows an account, or stops following it.
    ///
    /// Following an account that approves its followers sends a request instead, which the returned
    /// relationship reports as ``MastodonRelationship/requested``. Unfollowing withdraws a request
    /// that has not been answered yet, so the one call covers both ways of taking it back.
    ///
    /// - Parameter id: The account's id **on this instance**, as for ``mute(_:notifications:)``.
    public func follow(_ id: String, isOn: Bool) async throws -> MastodonRelationship {
        var request = try request(path: "api/v1/accounts/\(id)/\(isOn ? "follow" : "unfollow")", query: [])
        request.httpMethod = "POST"
        // No parameters: the defaults — boosts shown, no notifications for every post — are what
        // following someone means in Mastodon's own interface.
        request.setValue("0", forHTTPHeaderField: "Content-Length")

        let reply = try await authorizedReply(for: request, forbidden: .writeNotAuthorized)
        do {
            return try JSONDecoder.mastodon.decode(MastodonRelationship.self, from: reply.data)
        } catch let error as DecodingError {
            throw MastodonError.unexpectedResponse(String(describing: error))
        }
    }

    private func accountList(_ path: String, limit: Int, maxID: String?) async throws -> MastodonAccountPage {
        var query = [URLQueryItem(name: "limit", value: String(min(limit, Self.maxAccountListLimit)))]
        if let maxID, !maxID.isEmpty {
            query.append(URLQueryItem(name: "max_id", value: maxID))
        }
        let (accounts, next) = try await page(path, query: query, as: [MastodonAccount].self)
        return MastodonAccountPage(accounts: accounts, nextMaxID: next)
    }

    // MARK: - Favouriting and boosting

    /// Favourites a status, or takes it back.
    ///
    /// - Parameter id: The **displayed** status's id, never a boost wrapper's. Acting on the
    ///   wrapper is asking the server to favourite somebody's act of boosting rather than the post
    ///   itself, and what a reader means by liking a boosted post is always the post.
    /// - Returns: The server's updated copy, which carries the authoritative counts and flags. Used
    ///   rather than assuming the outcome, so a row cannot end up showing a state the instance
    ///   disagrees with.
    public func favourite(_ id: MastodonStatusID, isOn: Bool) async throws -> MastodonStatus {
        try await write("api/v1/statuses/\(id.rawValue)/\(isOn ? "favourite" : "unfavourite")")
    }

    /// Boosts a status, or takes the boost back.
    ///
    /// A boost returns the **wrapper** the server just created, whose `reblog` is the post. So the
    /// flags and counts worth reading back come from ``MastodonStatus/displayStatus`` — reading
    /// them off the outer status reports a brand-new boost with no favourites and no boosts, which
    /// would blank the row's counts on success.
    public func reblog(_ id: MastodonStatusID, isOn: Bool) async throws -> MastodonStatus {
        try await write("api/v1/statuses/\(id.rawValue)/\(isOn ? "reblog" : "unreblog")")
    }

    /// Finds the id this instance files a post under, given the post's public URL.
    ///
    /// The step that makes acting as a second account possible at all. A status id is local to the
    /// instance that minted it, so an account on another instance cannot use it — the shared name
    /// for a post across the fediverse is its URL, and `search` with `resolve=true` is how an
    /// instance is asked to go and fetch it if it has not seen it before.
    ///
    /// - Returns: The status as this instance holds it, or nil if it will not resolve one.
    public func resolveStatus(url: URL) async throws -> MastodonStatus? {
        let results = try await get(
            "api/v2/search",
            query: [
                URLQueryItem(name: "q", value: url.absoluteString),
                // Without this the endpoint only searches what the instance already has indexed,
                // which for a post nobody there follows is nothing.
                URLQueryItem(name: "resolve", value: "true"),
                URLQueryItem(name: "type", value: "statuses"),
                URLQueryItem(name: "limit", value: "1"),
            ],
            as: MastodonSearchResults.self
        )
        return results.statuses.first
    }

    /// Finds the id this instance files an account under, given an address for it.
    ///
    /// The account counterpart of ``resolveStatus(url:)``, for following as an account other than
    /// the one a profile was opened through: an account id is as local to its instance as a status
    /// id is.
    ///
    /// - Parameter query: The account's ActivityPub URI, or its `user@domain` handle. Both resolve
    ///   through `search` with `resolve=true`, which fetches the account if the instance has never
    ///   seen it.
    /// - Returns: The account as this instance holds it, or nil if it will not resolve one.
    public func resolveAccount(_ query: String) async throws -> MastodonAccount? {
        let results = try await get(
            "api/v2/search",
            query: [
                URLQueryItem(name: "q", value: query),
                URLQueryItem(name: "resolve", value: "true"),
                URLQueryItem(name: "type", value: "accounts"),
                URLQueryItem(name: "limit", value: "1"),
            ],
            as: MastodonSearchResults.self
        )
        return results.accounts?.first
    }

    // MARK: - Muting

    /// Stops an account's posts reaching this account's home timeline.
    ///
    /// `notifications: true` — the endpoint's own default — so muting also silences the person's
    /// replies and mentions. A mute that left notifications coming through would not be the thing
    /// the word means to anyone using it, and the reader who reached for it would have to find the
    /// second switch themselves.
    ///
    /// No duration is sent, so the mute is indefinite. Mastodon's `duration` is for temporary
    /// mutes, and offering a timer in a context menu is a different feature from the one this is.
    ///
    /// - Parameter accountID: The account's id **on this instance**. Ids are minted per instance,
    ///   so this is only ever the id the acting account's own server knows the person by — which is
    ///   the reason ``StatusInteractions`` only ever mutes as the account a post arrived in.
    public func mute(_ accountID: String, notifications: Bool = true) async throws -> MastodonRelationship {
        var request = try request(path: "api/v1/accounts/\(accountID)/mute", query: [])
        request.httpMethod = "POST"
        Self.setForm(["notifications": notifications ? "true" : "false"], on: &request)

        let reply = try await authorizedReply(for: request, forbidden: .writeNotAuthorized)
        do {
            return try JSONDecoder.mastodon.decode(MastodonRelationship.self, from: reply.data)
        } catch let error as DecodingError {
            throw MastodonError.unexpectedResponse(String(describing: error))
        }
    }

    // MARK: - Posting

    /// Posts a status, optionally as a reply to another.
    ///
    /// - Parameter idempotencyKey: Sent as `Idempotency-Key`, and not optional on purpose. A reply
    ///   is the one request in this app where a retry is genuinely dangerous: `HTTPClient` retries a
    ///   5xx, and a gateway that times out *after* the instance accepted the post would otherwise
    ///   produce the post twice, publicly, with no way to tell it happened. Mastodon collapses
    ///   repeats of the same key onto the first post for some hours, which turns that into a no-op.
    ///   The key must therefore be derived from the draft and stay the same across retries — never
    ///   generated per attempt.
    /// - Parameter spoilerText: The content warning. Empty means none; the field is only sent when
    ///   it has something in it, because sending `spoiler_text=` empty marks some instances' posts
    ///   as warned with a blank warning.
    /// - Parameter language: An ISO 639 code. Nil leaves it to the instance, which takes the
    ///   account's default posting language, or guesses from the text when there is none.
    public func postStatus(
        _ text: String,
        inReplyTo: MastodonStatusID? = nil,
        visibility: MastodonVisibility,
        spoilerText: String = "",
        language: String? = nil,
        idempotencyKey: String
    ) async throws -> MastodonStatus {
        var fields = [
            "status": text,
            "visibility": visibility.rawValue,
        ]
        if let inReplyTo {
            fields["in_reply_to_id"] = inReplyTo.rawValue
        }
        let warning = spoilerText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !warning.isEmpty {
            fields["spoiler_text"] = warning
        }
        if let language, !language.isEmpty {
            fields["language"] = language
        }

        var request = try request(path: "api/v1/statuses", query: [])
        request.httpMethod = "POST"
        request.setValue(idempotencyKey, forHTTPHeaderField: "Idempotency-Key")
        Self.setForm(fields, on: &request)

        do {
            let reply = try await authorizedReply(for: request, forbidden: .writeNotAuthorized)
            do {
                return try JSONDecoder.mastodon.decode(MastodonStatus.self, from: reply.data)
            } catch let error as DecodingError {
                throw MastodonError.unexpectedResponse(String(describing: error))
            }
        } catch let error as HTTPError where error.isUnprocessable {
            // The instance read it and said no — over its character limit, or a visibility it does
            // not offer. Its own explanation is in the body and is deliberately not carried out of
            // here: an `HTTPError` holds the request, whose header holds the token.
            throw MastodonError.rejected
        }
    }

    // MARK: - Editing

    /// What a post was written as: its plain text and its content warning.
    ///
    /// `GET /api/v1/statuses/:id/source`, since Mastodon 3.5. The status itself only carries the
    /// rendered HTML, which has lost the difference between a typed URL and its shortened link
    /// text, and a mention's handle and its display. Editing has to start from what the author
    /// typed, or saving an untouched post would change it.
    public func statusSource(_ id: MastodonStatusID) async throws -> MastodonStatusSource {
        try await get("api/v1/statuses/\(id.rawValue)/source", query: [], as: MastodonStatusSource.self)
    }

    /// Replaces the text of one of the account's own posts.
    ///
    /// `PUT /api/v1/statuses/:id`. Mastodon treats every field of an edit as the post's new state,
    /// including the ones left out: a post edited without `media_ids` loses its attachments, one
    /// without `spoiler_text` its content warning, and one without `sensitive` its media's
    /// sensitive flag. So all of them are sent, the attachments in their existing order.
    ///
    /// A poll cannot be carried over the same way. Sending its options back would restart its
    /// deadline, and leaving it out deletes it — which is why this has no poll parameter, and why
    /// the app does not offer to edit a post that has one.
    ///
    /// - Parameter sensitive: Sent only when true. The instance reads the form value `false` as a
    ///   string, which Ruby counts as set, and would then clear the flag that a content warning
    ///   implies.
    /// - Parameter language: An ISO 639 code. Nil keeps the post's language.
    public func editStatus(
        _ id: MastodonStatusID,
        text: String,
        spoilerText: String,
        sensitive: Bool,
        language: String?,
        mediaIDs: [String]
    ) async throws -> MastodonStatus {
        var fields = [
            "status": text,
            "spoiler_text": spoilerText.trimmingCharacters(in: .whitespacesAndNewlines),
        ]
        if sensitive {
            fields["sensitive"] = "true"
        }
        if let language, !language.isEmpty {
            fields["language"] = language
        }

        var request = try request(path: "api/v1/statuses/\(id.rawValue)", query: [])
        request.httpMethod = "PUT"
        Self.setForm(fields, lists: ["media_ids[]": mediaIDs], on: &request)

        do {
            let reply = try await authorizedReply(for: request, forbidden: .writeNotAuthorized)
            do {
                return try JSONDecoder.mastodon.decode(MastodonStatus.self, from: reply.data)
            } catch let error as DecodingError {
                throw MastodonError.unexpectedResponse(String(describing: error))
            }
        } catch let error as HTTPError where error.isUnprocessable {
            // Over the limit, or an attachment the instance no longer has. See `postStatus`.
            throw MastodonError.rejected
        }
    }

    // MARK: - Deleting

    /// Deletes one of the account's own posts, with its media.
    ///
    /// `DELETE /api/v1/statuses/:id`. The answer is the deleted post with its source text, meant for
    /// writing it again; there is nothing here to do with it, so it is not decoded.
    public func deleteStatus(_ id: MastodonStatusID) async throws {
        var request = try request(path: "api/v1/statuses/\(id.rawValue)", query: [])
        request.httpMethod = "DELETE"
        _ = try await authorizedReply(for: request, forbidden: .writeNotAuthorized)
    }

    // MARK: - Link header

    /// Extracts the `max_id` of the `rel="next"` link.
    ///
    /// The guidelines prefer following the `Link` header over building `max_id` by hand, because
    /// the server knows its own id scheme. Only the `max_id` parameter is kept rather than the
    /// whole URL: the walk has to persist this cursor across app launches, and storing a full
    /// instance-specific URL would break the moment the user's instance changed hostname.
    ///
    /// Format: `<https://host/api/v1/timelines/home?max_id=123>; rel="next", <...>; rel="prev"`
    static func maxID(fromLinkHeader header: String?) -> String? {
        guard let header else { return nil }

        for link in splitLinks(header) {
            guard let openBracket = link.firstIndex(of: "<"),
                  let closeBracket = link.firstIndex(of: ">"),
                  openBracket < closeBracket
            else { continue }

            let parameters = link[link.index(after: closeBracket)...]
            // Match `rel="next"` and the unquoted `rel=next` some proxies rewrite it to.
            guard parameters.contains("rel=\"next\"") || parameters.contains("rel=next") else { continue }

            let urlString = String(link[link.index(after: openBracket)..<closeBracket])
            guard let components = URLComponents(string: urlString) else { continue }
            if let value = components.queryItems?.first(where: { $0.name == "max_id" })?.value, !value.isEmpty {
                return value
            }
        }
        return nil
    }

    /// Splits a `Link` header on the commas that separate entries.
    ///
    /// Not a plain `split(separator: ",")`: a URL may legitimately contain a comma inside its query
    /// string, and splitting there would corrupt the link. Only commas outside `<...>` separate.
    private static func splitLinks(_ header: String) -> [String] {
        var links: [String] = []
        var current = ""
        var insideBrackets = false

        for character in header {
            switch character {
            case "<":
                insideBrackets = true
                current.append(character)
            case ">":
                insideBrackets = false
                current.append(character)
            case "," where !insideBrackets:
                links.append(current)
                current = ""
            default:
                current.append(character)
            }
        }
        if !current.isEmpty { links.append(current) }
        return links
    }

    // MARK: - Request plumbing

    private func get<Value: Decodable & Sendable>(
        _ path: String,
        query: [URLQueryItem],
        as type: Value.Type
    ) async throws -> Value {
        let reply = try await authorizedReply(for: try request(path: path, query: query))
        do {
            return try JSONDecoder.mastodon.decode(Value.self, from: reply.data)
        } catch let error as DecodingError {
            throw MastodonError.unexpectedResponse(String(describing: error))
        }
    }

    /// A `GET` that pages, with the `max_id` of its `rel="next"` link.
    private func page<Value: Decodable & Sendable>(
        _ path: String,
        query: [URLQueryItem],
        as type: Value.Type
    ) async throws -> (Value, nextMaxID: String?) {
        let reply = try await authorizedReply(for: try request(path: path, query: query))
        do {
            let value = try JSONDecoder.mastodon.decode(Value.self, from: reply.data)
            return (value, Self.maxID(fromLinkHeader: reply.header("Link")))
        } catch let error as DecodingError {
            throw MastodonError.unexpectedResponse(String(describing: error))
        }
    }

    /// `POST` to an endpoint that takes no body and answers with a status.
    private func write(_ path: String) async throws -> MastodonStatus {
        var request = try request(path: path, query: [])
        request.httpMethod = "POST"
        // Mastodon's action endpoints take no parameters, but some reverse proxies reject a POST
        // with neither a body nor a length.
        request.setValue("0", forHTTPHeaderField: "Content-Length")

        let reply = try await authorizedReply(for: request, forbidden: .writeNotAuthorized)
        do {
            return try JSONDecoder.mastodon.decode(MastodonStatus.self, from: reply.data)
        } catch let error as DecodingError {
            throw MastodonError.unexpectedResponse(String(describing: error))
        }
    }

    /// - Parameter forbidden: What a 403 means for this request, when it can mean a missing scope
    ///   rather than a dead token. Every write can be refused for want of a scope; of the reads,
    ///   only notifications and relationships can, because `read:notifications` and `read:follows`
    ///   are the `read:` scopes added after the first version. On every other read the two are not worth telling apart, and
    ///   conflating them there keeps existing error messages intact.
    private func authorizedReply(
        for request: URLRequest,
        forbidden: MastodonError? = nil
    ) async throws -> HTTPReply {
        var attempt = request
        if let accessToken {
            attempt.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        }

        do {
            return try await http.reply(for: attempt)
        } catch let error as HTTPError where error.isUnauthorized {
            // Deliberately no retry: unlike FreshRSS, there is no credential to re-derive. A
            // Mastodon token is valid until revoked, so a 401 means the user has to authorise
            // again — retrying would just fail identically.
            if let forbidden, case .status(let code, _) = error, code == 403 {
                throw forbidden
            }
            throw MastodonError.tokenRevoked
        }
    }

    private func request(path: String, query: [URLQueryItem]) throws -> URLRequest {
        URLRequest(url: try Self.endpoint(instanceURL: instanceURL, path: path, query: query))
    }

    /// Attaches a form-encoded body, and the header that says so.
    ///
    /// Form-encoded rather than JSON because that is what the Mastodon API documents for these
    /// endpoints, and what every instance and every reverse proxy in front of one is certain to
    /// accept. `Content-Length` comes along with it for the same reason ``write(_:)`` sets one.
    ///
    /// Percent-encoding against an explicit unreserved set rather than `.urlQueryAllowed`, which
    /// permits `&`, `=` and `+` through — so a post containing any of them would be read back by
    /// the instance as extra form fields, or have its pluses turned into spaces. A reply is free
    /// text written by a person, so it contains those characters routinely.
    ///
    /// - Parameter lists: Fields that repeat, such as `media_ids[]`, each written once per value
    ///   and in the order given, after the single fields. The order of a list is meaningful: it is
    ///   the order of a post's attachments.
    static func setForm(
        _ fields: [String: String],
        lists: [String: [String]] = [:],
        on request: inout URLRequest
    ) {
        let unreserved = CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
        )
        // Sorted so the body is a function of the fields alone: an idempotency key covers a
        // repeat of the same post, and a test asserting on a body cannot assert on a dictionary
        // ordering that changes per launch.
        let single = fields.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
        let repeated = lists.sorted { $0.key < $1.key }.flatMap { key, values in
            values.map { (key, $0) }
        }
        let body = (single + repeated)
            .map { key, value in
                let encodedKey = key.addingPercentEncoding(withAllowedCharacters: unreserved) ?? key
                let encodedValue = value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? value
                return "\(encodedKey)=\(encodedValue)"
            }
            .joined(separator: "&")
            .data(using: .utf8) ?? Data()

        request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue(String(body.count), forHTTPHeaderField: "Content-Length")
        request.httpBody = body
    }

    /// Builds an endpoint URL, tolerating however the user typed the instance.
    ///
    /// People enter an instance as `mastodon.social`, `@user@mastodon.social`, or with a scheme and
    /// a trailing slash. Normalising here means the account setup screen does not have to.
    static func endpoint(instanceURL: URL, path: String, query: [URLQueryItem]) throws -> URL {
        var base = instanceURL.absoluteString.trimmingCharacters(in: .whitespaces)
        while base.hasSuffix("/") { base.removeLast() }

        guard var components = URLComponents(string: "\(base)/\(path)") else {
            throw MastodonError.invalidInstanceURL(instanceURL.absoluteString)
        }
        if !query.isEmpty {
            components.queryItems = query
        }
        guard let url = components.url else {
            throw MastodonError.invalidInstanceURL(instanceURL.absoluteString)
        }
        return url
    }

    /// Turns whatever the user typed into an instance base URL.
    public static func normalisedInstanceURL(from input: String) -> URL? {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        // Order matters. A full URL already names its host, so the `@` handling applies only to a
        // bare handle — doing it first would turn `https://host/@user` into the host `user`.
        if text.contains("://") {
            while text.hasSuffix("/") { text.removeLast() }
        } else {
            // `@user@host` and `user@host` both name the host after the last `@`.
            if let lastAt = text.lastIndex(of: "@") {
                text = String(text[text.index(after: lastAt)...])
            }
            while text.hasSuffix("/") { text.removeLast() }
            text = "https://\(text)"
        }

        guard let url = URL(string: text), let host = url.host(), host.contains(".") else { return nil }
        // Rebuild from scheme and host alone, discarding any path the user pasted — an instance
        // base URL with a path would silently break every endpoint.
        return URL(string: "https://\(host)")
    }
}
