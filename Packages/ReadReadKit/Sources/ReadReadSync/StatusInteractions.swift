import Foundation
import MastodonAPI
import ReadReadModel
import ReadReadSupport

/// Favouriting and boosting a Mastodon post, as any of the reader's accounts.
///
/// The first thing in this app that *writes* to a server. Everything else — FreshRSS included, and
/// deliberately — only ever reads, so the boundary is worth drawing sharply: this type is the whole
/// of the write surface, it touches nothing but the four action endpoints, and it is reached only
/// from a menu the reader opened on a post they were looking at. Nothing here runs on a timer.
///
/// Credentials never leave it. The token is read from the Keychain, handed straight to a client
/// built for the one call, and dropped — the same arrangement `AccountConnections` uses, and for
/// the same reason: nothing above this has any way to ask for one.
public struct StatusInteractions: Sendable {

    public enum Action: Sendable, Equatable {
        case favourite(isOn: Bool)
        case boost(isOn: Bool)
    }

    /// Why an action could not be carried out, in terms the UI can turn into a sentence.
    ///
    /// Each case exists because it has a *different* answer for the reader. That is also why none
    /// of them carries the underlying error: a `MastodonError` or an `HTTPError` can hold the
    /// request that produced it, and that request's header carries the access token — so the
    /// message shown is always built from the case, never interpolated from the error.
    public enum Failure: Error, Sendable, Equatable {

        /// The item is not a Mastodon post, or its stored payload will not decode.
        case notAStatus

        /// No credential for the account chosen. It has been signed out, or the Keychain item is
        /// gone.
        case missingCredential(account: String)

        /// The account's address is unusable.
        case invalidServerURL(account: String)

        /// The token predates this app asking for write scopes. Signing in again is the fix, and
        /// it is the failure a reader hits first after this feature ships.
        case writeNotAuthorized(account: String)

        /// The token has been revoked at the instance.
        case tokenRevoked(account: String)

        /// The chosen account's instance cannot find the post. Only reachable when acting as an
        /// account other than the one the post arrived in.
        case notFoundOnInstance(account: String)

        /// The instance read the post and refused it — over its character limit, most often.
        ///
        /// The only failure here whose answer is "change what you wrote" rather than "try again" or
        /// "sign in again", which is why it is a case of its own.
        case rejected(account: String)

        /// The row carries no Mastodon account id for the person to be muted.
        ///
        /// A store written before the author's id was recorded, on a row whose payload will not
        /// decode either. Its own case because "we cannot tell which account that is" is not the
        /// same answer as "the server said no".
        case noAuthorToMute

        /// The post has a poll, which an edit would either delete or restart. See
        /// `MastodonClient.editStatus`.
        case pollNotEditable

        /// Anything else: the instance is down, the network is gone, the post was deleted.
        case failed
    }

    /// What the server said afterwards, ready to be written onto the row.
    ///
    /// Read back rather than assumed. The counts are the instance's, and a reader who boosts a
    /// post whose boost count has moved since the last refresh should see the true figure rather
    /// than the stale one plus one.
    public struct Outcome: Sendable, Equatable {

        public var isFavourited: Bool?
        public var isReblogged: Bool?
        public var favouriteCount: Int
        public var reblogCount: Int

        /// Whether the flags describe the account that owns the row.
        ///
        /// False when the reader acted as one of their *other* accounts. The counts are still
        /// worth taking — they are a property of the post, not of the viewer — but the flags are
        /// that other account's state, and writing them onto this row would make it claim the
        /// owning account had liked something it had not. See ``apply(_:to:)``.
        public var describesOwningAccount: Bool

        public init(
            isFavourited: Bool?,
            isReblogged: Bool?,
            favouriteCount: Int,
            reblogCount: Int,
            describesOwningAccount: Bool
        ) {
            self.isFavourited = isFavourited
            self.isReblogged = isReblogged
            self.favouriteCount = favouriteCount
            self.reblogCount = reblogCount
            self.describesOwningAccount = describesOwningAccount
        }
    }

    /// The account to act as, reduced to plain values.
    ///
    /// A struct rather than the `AccountRecord`, because a SwiftData model is not `Sendable` and
    /// this work has to leave the main actor — the Keychain read alone can block behind a
    /// SecurityAgent prompt, which on the main actor freezes the window that would show it.
    public struct Actor: Sendable, Equatable {

        public var id: UUID
        public var displayName: String
        public var serverURLString: String?

        /// The account's own username on its instance, without a domain. Empty when the record
        /// does not know it. Only used to recognise the account's own posts; see
        /// ``StatusInteractions/isOwnPost(authorHandle:owner:)``.
        public var username: String

        public init(id: UUID, displayName: String, serverURLString: String?, username: String = "") {
            self.id = id
            self.displayName = displayName
            self.serverURLString = serverURLString
            self.username = username
        }
    }

    private let keychain: KeychainStore
    private let http: HTTPClient

    public init(keychain: KeychainStore = KeychainStore(), http: HTTPClient = HTTPClient()) {
        self.keychain = keychain
        self.http = http
    }

    /// What a reply says, and how it is to be sent.
    ///
    /// A value rather than a pile of parameters, because it is assembled in the composer, carried
    /// across an actor hop, and — the part that matters — has to survive a *retry* unchanged. See
    /// ``idempotencyKey``.
    public struct Reply: Sendable, Equatable {

        public var text: String

        /// The content warning. Empty means none.
        public var spoilerText: String

        public var visibility: MastodonVisibility

        /// The language the reply is written in, as an ISO 639 code. Nil leaves it to the
        /// instance.
        public var language: String?

        /// Identifies this draft to the instance, so a retry cannot post it twice.
        ///
        /// Belongs to the *draft*, not to the attempt: it is minted once when the composer opens
        /// and travels with the text. A key generated at send time would be a new key on every
        /// retry, which is exactly the same as having none — and the failure that buys is two
        /// copies of a reply, published, with nothing in the app to say it happened.
        public var idempotencyKey: String

        public init(
            text: String,
            spoilerText: String = "",
            visibility: MastodonVisibility,
            language: String? = nil,
            idempotencyKey: String = UUID().uuidString
        ) {
            self.text = text
            self.spoilerText = spoilerText
            self.visibility = visibility
            self.language = language
            self.idempotencyKey = idempotencyKey
        }
    }

    /// Carries out one action.
    ///
    /// - Parameters:
    ///   - statusID: The **displayed** status's id on the *owning* account's instance. Ignored when
    ///     acting as another account, which cannot use it.
    ///   - statusURL: The post's public URL. Required only for the cross-account case, where it is
    ///     the sole name for the post both instances agree on.
    ///   - isOwningAccount: Whether `account` is the one whose timeline the post arrived in.
    public func perform(
        _ action: Action,
        statusID: String,
        statusURL: URL?,
        as account: Actor,
        isOwningAccount: Bool
    ) async throws -> Outcome {
        let client = try await client(for: account)
        let targetID = try await targetID(
            statusID: statusID,
            statusURL: statusURL,
            on: client,
            as: account,
            isOwningAccount: isOwningAccount
        )

        do {
            let updated: MastodonStatus
            switch action {
            case .favourite(let isOn):
                updated = try await client.favourite(targetID, isOn: isOn)
            case .boost(let isOn):
                updated = try await client.reblog(targetID, isOn: isOn)
            }

            // `displayStatus`, because boosting answers with the wrapper the server just created:
            // its own counts are zero and its own flags describe the boost, so reading the outer
            // status would blank the row.
            let subject = updated.displayStatus
            return Outcome(
                isFavourited: subject.favourited,
                isReblogged: subject.reblogged,
                favouriteCount: subject.favouritesCount,
                reblogCount: subject.reblogsCount,
                describesOwningAccount: isOwningAccount
            )
        } catch {
            throw Self.failure(from: error, account: account.displayName)
        }
    }

    // MARK: - Replying

    /// Posts a reply to a status, as one of the reader's accounts.
    ///
    /// Reaches the same two-instance problem boosting has, and solves it the same way: a status id
    /// belongs to the instance that minted it, so replying as a *different* account means resolving
    /// the post by its URL first. Handled here rather than by the composer, which has no business
    /// knowing that a post has more than one id.
    ///
    /// - Returns: The reply as the instance created it, for the reading pane to show below the post
    ///   it answers. Its ids belong to `account`'s instance, which is not necessarily the one the
    ///   answered post arrived through.
    public func reply(
        _ reply: Reply,
        toStatusID statusID: String,
        statusURL: URL?,
        as account: Actor,
        isOwningAccount: Bool
    ) async throws -> MastodonStatus {
        let client = try await client(for: account)
        let targetID = try await targetID(
            statusID: statusID,
            statusURL: statusURL,
            on: client,
            as: account,
            isOwningAccount: isOwningAccount
        )

        do {
            return try await client.postStatus(
                reply.text,
                inReplyTo: targetID,
                visibility: reply.visibility,
                spoilerText: reply.spoilerText,
                language: reply.language,
                idempotencyKey: reply.idempotencyKey
            )
        } catch {
            throw Self.failure(from: error, account: account.displayName)
        }
    }

    // MARK: - Editing

    /// One of the reader's own posts, as it stands on the instance, ready to be edited.
    public struct EditablePost: Sendable, Equatable {

        /// The post's id on the author's instance.
        public var statusID: String

        /// What the author typed, rather than the HTML the instance rendered from it.
        public var text: String
        public var spoilerText: String

        /// An ISO 639 code, or nil when the instance never recorded one.
        public var language: String?

        /// Carried through the edit unchanged. Mastodon takes an edit as the post's whole new
        /// state, so anything not sent back is removed — see `MastodonClient.editStatus`.
        public var isSensitive: Bool
        public var mediaIDs: [String]

        public init(
            statusID: String,
            text: String,
            spoilerText: String,
            language: String?,
            isSensitive: Bool,
            mediaIDs: [String]
        ) {
            self.statusID = statusID
            self.text = text
            self.spoilerText = spoilerText
            self.language = language
            self.isSensitive = isSensitive
            self.mediaIDs = mediaIDs
        }
    }

    /// What an edit changes. Everything else about the post stays as it is.
    public struct Edit: Sendable, Equatable {

        public var text: String

        /// The content warning. Empty removes it.
        public var spoilerText: String

        /// An ISO 639 code. Nil keeps the post's language.
        public var language: String?

        public init(text: String, spoilerText: String = "", language: String? = nil) {
            self.text = text
            self.spoilerText = spoilerText
            self.language = language
        }
    }

    /// Which of the reader's accounts wrote a post, if any did — the one account that can edit it.
    ///
    /// Not only the account the post arrived in. A reader with two accounts sees their own posts
    /// arrive in the other one's timeline too, and the copy the merged lists keep may well be that
    /// one — see `DuplicateElection`. The post is no less theirs to edit for it.
    ///
    /// Matched on the handle, because that is what the row carries. A bare `acct`, without a
    /// domain, is an account on the instance the post arrived through, so it can only be the
    /// owning account. One with a domain is matched against the username and the server of every
    /// account. That assumes an instance's handles carry the host it is reached at, which is true
    /// unless the instance serves its web interface from a different domain than its handles.
    ///
    /// - Parameters:
    ///   - authorHandle: The row's ``CachedItem/authorHandle``: the displayed post's `acct`.
    ///   - ownerID: The account the post arrived in.
    ///   - accounts: Every account that could act.
    public static func author(
        ofPostBy authorHandle: String?,
        arrivedIn ownerID: UUID,
        among accounts: [Actor]
    ) -> Actor? {
        guard let authorHandle else { return nil }
        let handle = AuthorMute.normalised(authorHandle).lowercased()
        let parts = handle.split(separator: "@", omittingEmptySubsequences: false)
        guard let username = parts.first, !username.isEmpty, parts.count <= 2 else { return nil }

        func isNamed(_ account: Actor) -> Bool {
            !account.username.isEmpty && AuthorMute.normalised(account.username).lowercased() == username
        }

        guard parts.count == 2 else {
            return accounts.first { $0.id == ownerID && isNamed($0) }
        }
        let domain = parts[1]
        return accounts.first { account in
            isNamed(account)
                && account.serverURLString.flatMap { URL(string: $0)?.host()?.lowercased() } == String(domain)
        }
    }

    /// Fetches one of the account's own posts as it stands, so it can be edited.
    ///
    /// When the post was seen through another of the reader's accounts, its id on the row is that
    /// account's instance's; the author's instance is asked what it calls the post first, by its
    /// URL, as replying as another account does.
    ///
    /// Read fresh rather than from the stored row: the row's payload holds the rendered HTML, not
    /// what was typed, and its attachments as of when it arrived.
    ///
    /// The status first and its source after, rather than both at once: a post with a poll is
    /// turned away on the status alone, without asking for a source nobody will see.
    ///
    /// - Throws: ``Failure/pollNotEditable`` for a post with a poll, and
    ///   ``Failure/notFoundOnInstance(account:)`` for one that is gone.
    public func editablePost(
        statusID: String,
        statusURL: URL?,
        as account: Actor,
        isOwningAccount: Bool
    ) async throws -> EditablePost {
        let client = try await client(for: account)
        let id = try await targetID(
            statusID: statusID,
            statusURL: statusURL,
            on: client,
            as: account,
            isOwningAccount: isOwningAccount
        )

        do {
            guard let status = try await client.status(id) else {
                throw Failure.notFoundOnInstance(account: account.displayName)
            }
            guard status.poll == nil else { throw Failure.pollNotEditable }
            let source = try await client.statusSource(id)

            return EditablePost(
                statusID: id.rawValue,
                text: source.text,
                spoilerText: source.spoilerText,
                language: status.language,
                isSensitive: status.sensitive,
                mediaIDs: status.mediaAttachments.map(\.id)
            )
        } catch {
            throw Self.failure(from: error, account: account.displayName)
        }
    }

    /// Saves an edit to one of the account's own posts.
    ///
    /// Answers with nothing; the caller fetches the post again through the same path a refresh
    /// uses, so the row is written exactly as any other update to it would be.
    public func edit(_ edit: Edit, of post: EditablePost, as account: Actor) async throws {
        let client = try await client(for: account)
        do {
            _ = try await client.editStatus(
                MastodonStatusID(post.statusID),
                text: edit.text,
                spoilerText: edit.spoilerText,
                sensitive: post.isSensitive,
                language: edit.language ?? post.language,
                mediaIDs: post.mediaIDs
            )
        } catch {
            throw Self.failure(from: error, account: account.displayName)
        }
    }

    // MARK: - Deleting

    /// Deletes one of the account's own posts.
    ///
    /// An instance that does not know the post counts as success when it confirms that the post is
    /// gone: it was deleted elsewhere, or a first attempt got through and only its answer was lost.
    /// Asked separately, because the same 404 answers an attempt to delete someone else's post.
    ///
    /// - Returns: The post's id on `account`'s instance.
    @discardableResult
    public func delete(
        statusID: String,
        statusURL: URL?,
        as account: Actor,
        isOwningAccount: Bool
    ) async throws -> String {
        let client = try await client(for: account)
        let id = try await targetID(
            statusID: statusID,
            statusURL: statusURL,
            on: client,
            as: account,
            isOwningAccount: isOwningAccount
        )

        do {
            try await client.deleteStatus(id)
        } catch {
            let failure = Self.failure(from: error, account: account.displayName)
            guard case .notFoundOnInstance = failure else { throw failure }

            let remaining: MastodonStatus?
            do {
                remaining = try await client.status(id)
            } catch {
                throw Self.failure(from: error, account: account.displayName)
            }
            guard remaining == nil else { throw failure }
        }
        return id.rawValue
    }

    // MARK: - Muting

    /// Mutes an account, as the account whose timeline its post arrived in.
    ///
    /// **Only ever the owning account**, and that is a property of muting rather than a shortcut
    /// taken here. Liking and boosting are things any of the reader's accounts can do to a post;
    /// muting is a statement about *one* account's own timeline — it is that account that stops
    /// receiving the posts. Muting "as" some other account would silence a timeline the reader was
    /// not looking at and leave the one they were looking at unchanged, which is the exact opposite
    /// of what the menu item appears to promise.
    ///
    /// It also could not work. The id below is minted by the owning account's instance, and there
    /// is no equivalent of ``MastodonClient/resolveStatus(url:)`` in play for accounts here: a
    /// second instance would have to be asked to look the person up by handle first, which is a
    /// second round trip to make an action do something nobody asked for.
    ///
    /// - Parameter authorAccountID: The post author's id **on the owning account's instance**.
    public func mute(authorAccountID: String, as account: Actor) async throws {
        guard !authorAccountID.isEmpty else { throw Failure.noAuthorToMute }

        let client = try await client(for: account)
        do {
            _ = try await client.mute(authorAccountID)
        } catch {
            throw Self.failure(from: error, account: account.displayName)
        }
    }

    // MARK: - Shared plumbing

    /// A client for one account, with its token read from the Keychain and held no longer than the
    /// call.
    ///
    /// The token never goes anywhere else: it is not returned, not logged, and not stored on this
    /// struct — the same arrangement `AccountConnections` uses, so that nothing above this layer
    /// has any way to ask for one.
    private func client(for account: Actor) async throws -> MastodonClient {
        guard
            let serverURLString = account.serverURLString,
            let serverURL = URL(string: serverURLString)
        else {
            throw Failure.invalidServerURL(account: account.displayName)
        }

        guard let token = try? await keychain.string(
            for: .mastodonAccessToken,
            key: account.id.uuidString
        ), !token.isEmpty else {
            throw Failure.missingCredential(account: account.displayName)
        }

        return MastodonClient(instanceURL: serverURL, accessToken: token, http: http)
    }

    /// What the acting instance calls this post.
    ///
    /// The owning account's instance minted the id the row already holds; any other account has to
    /// be told the URL and asked what *it* calls the post, because a status id is local to the
    /// instance that issued it.
    private func targetID(
        statusID: String,
        statusURL: URL?,
        on client: MastodonClient,
        as account: Actor,
        isOwningAccount: Bool
    ) async throws -> MastodonStatusID {
        if isOwningAccount { return MastodonStatusID(statusID) }

        guard let statusURL else {
            throw Failure.notFoundOnInstance(account: account.displayName)
        }
        do {
            guard let resolved = try await client.resolveStatus(url: statusURL) else {
                throw Failure.notFoundOnInstance(account: account.displayName)
            }
            return resolved.displayStatus.id
        } catch let failure as Failure {
            throw failure
        } catch {
            throw Self.failure(from: error, account: account.displayName)
        }
    }

    /// Writes an outcome onto the row the reader acted on.
    ///
    /// The counts always, the flags only when the acting account owns the row. That asymmetry is
    /// the whole of it: a post's favourite count is a fact about the post and true whoever asked,
    /// while "favourited" is a fact about one account. Boosting as a second account and then
    /// writing `isReblogged = true` here would make the row offer *Unboost* to the first account,
    /// which would fail — or worse, succeed against a boost it never made.
    ///
    /// Does not save. The caller owns the context and knows whether anything else is pending.
    @MainActor
    public static func apply(_ outcome: Outcome, to item: CachedItem, at date: Date = .now) {
        // Stamped first, so a refresh already in flight cannot put the counts from before this
        // back. See ``CachedItem/interactedAt``.
        item.interactedAt = date
        item.favouriteCount = outcome.favouriteCount
        item.reblogCount = outcome.reblogCount

        guard outcome.describesOwningAccount else { return }
        // Only when the server actually said. A nil here would mean the instance omitted the
        // field, and overwriting a known state with "unknown" is strictly worse than keeping it.
        if let isFavourited = outcome.isFavourited { item.isFavourited = isFavourited }
        if let isReblogged = outcome.isReblogged { item.isReblogged = isReblogged }
    }

    /// Maps a client error onto a case, discarding the error itself.
    ///
    /// Case by case, and never interpolating the error's own description: a `MastodonError` or an
    /// `HTTPError` can carry the `URLRequest` that produced it, whose `Authorization` header is the
    /// account's token. Anything printed from one of these would put that token on screen and into
    /// whatever the reader pasted it into.
    static func failure(from error: any Error, account: String) -> Failure {
        if let failure = error as? Failure { return failure }

        if let mastodon = error as? MastodonError {
            switch mastodon {
            case .writeNotAuthorized: return .writeNotAuthorized(account: account)
            case .tokenRevoked: return .tokenRevoked(account: account)
            case .statusNotFound: return .notFoundOnInstance(account: account)
            case .invalidInstanceURL: return .invalidServerURL(account: account)
            case .rejected: return .rejected(account: account)
            // Notifications are never fetched while acting on a post; answered like any other
            // failure rather than given a case of their own.
            case .unexpectedResponse, .authorizationFailed, .notificationsNotAuthorized: return .failed
            }
        }

        if let http = error as? HTTPError, case .status(let code, _) = http {
            // A deleted post, or one the acting instance will not serve. Distinguished from the
            // catch-all because "gone" is worth saying: retrying will never work.
            if code == 404 || code == 410 { return .notFoundOnInstance(account: account) }
        }

        return .failed
    }
}
