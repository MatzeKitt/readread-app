import Foundation
import ReadReadModel
import ReadReadSupport

/// Walks a Mastodon home timeline and writes what it finds, one page at a time, resumably.
///
/// A second walk, over the account's mention notifications, writes into the same timeline: see
/// ``ingestMentions(budget:historyWindowDays:now:)``. So does a third, over the conversations the
/// reader has subscribed to: see ``ingestReplies(to:subscriptionID:budget:historyWindowDays:now:)``.
///
/// Structurally the same two-cursor walk as the FreshRSS planner, for the same reason: a run that
/// is cut short must not raise the stop line past pages it never fetched. The differences are all
/// in the provider:
///
/// - Pagination is `max_id` taken from the `Link` header, not an opaque continuation token.
/// - Ids are **opaque strings** compared length-then-lexically, never parsed as integers.
/// - There is no separate server-insertion timestamp, so `ingestKey` is the timeline entry's own
///   `created_at`.
public struct MastodonIngestPlanner: Sendable {

    public static let homeStreamKey = "home"

    /// The cursor stream for ``ingestMentions(budget:historyWindowDays:now:)``.
    public static let mentionsStreamKey = "mentions"

    private let client: MastodonClient
    private let sink: any IngestSink
    private let accountID: UUID
    private let pageSize: Int

    public init(
        client: MastodonClient,
        sink: any IngestSink,
        accountID: UUID,
        pageSize: Int = MastodonClient.maxTimelineLimit
    ) {
        self.client = client
        self.sink = sink
        self.accountID = accountID
        self.pageSize = pageSize
    }

    /// Registers the home timeline as a sidebar source.
    public func refreshSource(title: String = "Home") async throws {
        try await sink.upsertSources([
            IngestedSource(
                id: SourceIdentifier.mastodonHome(accountID: accountID),
                accountID: accountID,
                kind: .status,
                title: title,
                sortIndex: 0
            ),
        ], accountID: accountID)
    }

    /// Walks the home timeline, newest-first, until it reaches known statuses, the end of the
    /// timeline, the history window, or the budget.
    ///
    /// - Parameter historyWindowDays: How far back to fetch, in days; `0` for everything. Unlike
    ///   FreshRSS there is no server-side bound to ask for — `timelines/home` takes only id
    ///   cursors — so the cutoff is applied to what comes back, and the walk stops on the first
    ///   page that reaches past it. Timelines are strictly id-ordered and Mastodon ids are
    ///   time-ordered, so "past it" really is the end of what matters.
    public func ingest(
        budget: IngestBudget = .foreground,
        historyWindowDays: Int = HistoryWindow.unlimited,
        now: Date = .now
    ) async throws -> IngestOutcome {
        try await walk(
            streamKey: Self.homeStreamKey,
            budget: budget,
            historyWindowDays: historyWindowDays,
            now: now
        ) { [client, pageSize] maxID in
            let page = try await client.homeTimeline(limit: pageSize, maxID: maxID)
            return WalkPage(
                entries: page.statuses.map { WalkEntry(id: $0.id, createdAt: $0.createdAt, status: $0) },
                nextMaxID: page.nextMaxID
            )
        }
    }

    /// Walks the posts that mention this account, and writes them into its home timeline.
    ///
    /// The home timeline only carries replies from accounts the reader follows. Everyone else's
    /// replies and mentions reach the account as notifications and nowhere else, so this is the
    /// walk that brings them in.
    ///
    /// Written into the home timeline rather than a list of their own, under the status's own item
    /// id. A reply from someone the reader follows arrives by both routes, and the shared id is what
    /// makes the second arrival an update of the same row rather than a duplicate. Ordered by the
    /// post's own time like everything else, so a reply sits where it was written.
    ///
    /// Its own stream with its own stop line, because it pages by **notification** ids, which are a
    /// different sequence from the status ids the home walk stops by.
    ///
    /// - Throws: ``MastodonError/notificationsNotAuthorized`` when the token was granted without
    ///   `read:notifications`; the home walk is unaffected by that and should carry on.
    public func ingestMentions(
        budget: IngestBudget = .foreground,
        historyWindowDays: Int = HistoryWindow.unlimited,
        now: Date = .now
    ) async throws -> IngestOutcome {
        try await walk(
            streamKey: Self.mentionsStreamKey,
            budget: budget,
            historyWindowDays: historyWindowDays,
            now: now
        ) { [client, pageSize] maxID in
            let page = try await client.mentionNotifications(limit: pageSize, maxID: maxID)
            return WalkPage(
                entries: page.notifications.map { notification in
                    WalkEntry(
                        id: notification.id,
                        createdAt: notification.createdAt,
                        // Anything but a mention is dropped here rather than by the server alone:
                        // an instance older than `types[]` answers with every kind, and a
                        // favourite's status is the reader's own post.
                        status: notification.type == "mention" ? notification.status : nil
                    )
                },
                nextMaxID: page.nextMaxID
            )
        }
    }

    /// Fetches the replies to a subscribed post, and writes the ones not seen before into this
    /// account's home timeline.
    ///
    /// Into the home timeline, under each reply's own item id, for the reason mentions go there: a
    /// reply from someone the reader follows also arrives through the home walk, and the shared id
    /// is what keeps that one row. Each row is marked with the subscription, which is what the
    /// subscription's own list selects on.
    ///
    /// ## Why this remembers ids rather than keeping a stop line
    ///
    /// The other walks stop at the newest id a completed run saw, which works because a timeline is
    /// ordered by id. A conversation is not a timeline in that sense. An instance mints a remote
    /// post's id from the time the post was *written*, so a reply that federates an hour late — or
    /// one the instance goes back and fetches when asked for the thread — arrives with an id from
    /// an hour ago, below any line drawn since, and a stop line would skip it for good. Losing
    /// late replies is losing exactly what the subscription is for.
    ///
    /// So a completed run records **every** reply id it was given, and the next one writes only
    /// the replies missing from that set. A conversation arrives whole in one response, so the set
    /// is bounded by the size of the thread. It is kept in the cursor's stop-line field, which for
    /// this stream has no line to hold; `highestSeenID` being empty still means what it means for
    /// every stream — no run has completed — so the first walk flags nothing as a late arrival.
    ///
    /// Remembering ids rather than writing everything every time is also what keeps retention
    /// working: a reply the cache pruned is still in the set, so it is not written straight back.
    ///
    /// - Parameter statusID: The subscribed post's id on this account's instance.
    /// - Returns: A complete outcome when the conversation was read, including when the post has
    ///   gone; one that stopped for its budget when there was no time left to ask.
    public func ingestReplies(
        to statusID: MastodonStatusID,
        subscriptionID: UUID,
        budget: IngestBudget = .foreground,
        historyWindowDays: Int = HistoryWindow.unlimited,
        now: Date = .now
    ) async throws -> IngestOutcome {
        let streamKey = Self.repliesStreamKey(for: subscriptionID)
        let state = try await sink.cursorState(accountID: accountID, streamKey: streamKey)
        let seen = Self.decodeSeenIDs(state.highestSeenID)

        var outcome = IngestOutcome()
        guard budget.maxPages > 0, budget.hasTimeRemaining() else {
            outcome.stoppedForBudget = true
            try await sink.abandonRun(accountID: accountID, streamKey: streamKey)
            return outcome
        }
        try Task.checkCancellation()

        let conversation: MastodonStatusContext
        do {
            conversation = try await client.context(of: statusID)
        } catch let error as HTTPError {
            // Deleted, or no longer visible to this account. A fact about the post, not a failure
            // to retry on every refresh: the subscription stays, with nothing more to bring in, and
            // the replies already fetched stay with it.
            guard case .status(let code, _) = error, code == 404 || code == 410 else { throw error }
            outcome.isComplete = true
            return outcome
        }
        outcome.pagesFetched = 1

        let cutoff = HistoryWindow.cutoff(forDays: historyWindowDays, now: now)
        let fresh = conversation.descendants.filter { reply in
            guard !seen.contains(reply.id.rawValue) else { return false }
            // Outside the window is left alone, as every walk leaves it. It is not recorded as
            // seen either, so widening the window later brings it in.
            if let cutoff, reply.createdAt < cutoff { return false }
            return true
        }

        // The whole conversation is the page: a reply answers the post or another reply, and both
        // are in hand, so its parent costs a request only when it is the subscribed post itself.
        let parents = await replyParents(
            for: fresh,
            onPage: conversation.ancestors + conversation.descendants,
            budget: budget
        )
        let items = fresh.map { reply in
            map(
                reply,
                replyParent: ReplyParentResolver.contextLookup(for: reply, replyParents: parents),
                replySubscriptionID: subscriptionID
            )
        }

        var seenNow = seen
        for reply in conversation.descendants {
            if let cutoff, reply.createdAt < cutoff { continue }
            seenNow.insert(reply.id.rawValue)
        }

        outcome.lateArrivals = try await sink.commit(
            items: items,
            accountID: accountID,
            streamKey: streamKey,
            resumeContinuation: "",
            pendingHighestSeenID: ""
        )
        outcome.itemsWritten = items.count
        outcome.isComplete = true

        try await sink.completeRun(
            accountID: accountID,
            streamKey: streamKey,
            highestSeenID: Self.encodeSeenIDs(seenNow),
            historyWindowDays: historyWindowDays
        )
        return outcome
    }

    /// The cursor stream for one subscription. Matches `ReplySubscription.streamKey`, which is what
    /// removing a subscription deletes.
    public static func repliesStreamKey(for subscriptionID: UUID) -> String {
        ReplySubscription.streamKey(for: subscriptionID)
    }

    /// The reply ids a completed run recorded. See ``ingestReplies(to:subscriptionID:budget:historyWindowDays:now:)``.
    ///
    /// Comma-separated, which no Mastodon id contains. Never empty once a run has completed: a
    /// conversation with no replies yet is recorded as the separator alone, so that the first reply
    /// to arrive afterwards is not mistaken for part of a first walk.
    static func decodeSeenIDs(_ raw: String) -> Set<String> {
        Set(raw.split(separator: ",").map(String.init))
    }

    static func encodeSeenIDs(_ ids: Set<String>) -> String {
        ids.isEmpty ? "," : ids.sorted().joined(separator: ",")
    }

    // MARK: - Walking

    /// One entry of a page: what the walk pages and stops by, and the post it brings, if any.
    private struct WalkEntry: Sendable {

        /// The stream's own id — a status id for the home timeline, a notification id for
        /// mentions.
        var id: MastodonStatusID
        var createdAt: Date

        /// Nil for an entry that only counts towards the cursors, such as a notification whose
        /// post has gone.
        var status: MastodonStatus?
    }

    private struct WalkPage: Sendable {
        var entries: [WalkEntry]
        var nextMaxID: String?
    }

    /// The two-cursor walk both streams share, newest first.
    ///
    /// One copy, because this is the part with the subtle bugs — the stop line must not rise past
    /// pages a cut-short run never fetched — and two copies could only ever disagree about it.
    private func walk(
        streamKey: String,
        budget: IngestBudget,
        historyWindowDays: Int,
        now: Date,
        fetchPage: @Sendable (_ maxID: String?) async throws -> WalkPage
    ) async throws -> IngestOutcome {
        let state = try await sink.cursorState(accountID: accountID, streamKey: streamKey)

        let cutoff = HistoryWindow.cutoff(forDays: historyWindowDays, now: now)

        // See `FreshRSSIngestPlanner.ingest` — a changed window discards the stop line for one run,
        // because widening it would otherwise fetch nothing.
        let windowChanged = state.historyWindowDays != historyWindowDays

        let stopLine = (state.highestSeenID.isEmpty || windowChanged)
            ? nil
            : MastodonStatusID(state.highestSeenID)

        // Only resume mid-walk if one was actually in progress; a leftover cursor from a completed
        // run would start this walk part-way down and skip everything newer.
        var maxID: String? = state.isWalkInProgress && !windowChanged && !state.resumeContinuation.isEmpty
            ? state.resumeContinuation
            : nil

        var pendingHighest: MastodonStatusID? = state.isWalkInProgress && !state.pendingHighestSeenID.isEmpty
            ? MastodonStatusID(state.pendingHighestSeenID)
            : nil

        var outcome = IngestOutcome()

        while true {
            guard outcome.pagesFetched < budget.maxPages, budget.hasTimeRemaining() else {
                outcome.stoppedForBudget = true
                break
            }
            try Task.checkCancellation()

            let requestedAt = Date()
            let page = try await fetchPage(maxID)
            outcome.pagesFetched += 1

            for entry in page.entries {
                if pendingHighest == nil || entry.id > pendingHighest! {
                    pendingHighest = entry.id
                }
            }

            var reachedStopLine = false
            var reachedCutoff = false
            var fresh: [MastodonStatus] = []
            var known: [MastodonStatus] = []
            for (index, entry) in page.entries.enumerated() {
                if let stopLine, entry.id <= stopLine {
                    reachedStopLine = true
                    known = Self.alreadyStored(page.entries[index...], cutoff: cutoff)
                    break
                }
                if let cutoff, entry.createdAt < cutoff {
                    // Ordered newest-first, so everything after this is older too.
                    reachedCutoff = true
                    break
                }
                if let status = entry.status {
                    fresh.append(status)
                }
            }

            let parents = await replyParents(
                for: fresh,
                onPage: page.entries.compactMap(\.status),
                budget: budget
            )
            let items = fresh.map { status in
                map(status, replyParent: ReplyParentResolver.contextLookup(for: status, replyParents: parents))
            }
            let nextContinuation = page.nextMaxID ?? ""

            let lateArrivals = try await sink.commit(
                items: items,
                accountID: accountID,
                streamKey: streamKey,
                resumeContinuation: nextContinuation,
                pendingHighestSeenID: pendingHighest?.rawValue ?? ""
            )
            outcome.itemsWritten += items.count
            outcome.lateArrivals += lateArrivals

            // The posts past the stop line are already stored, and the walk will never write them
            // again — but they are in hand, so their counts, flags and polls are brought up to date
            // for nothing. Only the live state: no parent lookup, no arrival judgement. Never fails
            // the walk; the posts above have been written, and these are as current as they were.
            if !known.isEmpty {
                _ = try? await sink.refresh(items: known.map { map($0) }, requestedAt: requestedAt)
            }

            // No `next` link means there is nothing older. An empty page means the same.
            if reachedStopLine || reachedCutoff || page.nextMaxID == nil || page.entries.isEmpty {
                outcome.isComplete = true
                break
            }
            maxID = page.nextMaxID
        }

        if outcome.isComplete {
            try await sink.completeRun(
                accountID: accountID,
                streamKey: streamKey,
                highestSeenID: pendingHighest?.rawValue ?? state.highestSeenID,
                historyWindowDays: historyWindowDays
            )
        } else {
            try await sink.abandonRun(accountID: accountID, streamKey: streamKey)
        }

        return outcome
    }

    /// The posts on a page from the stop line down, which an earlier run already wrote.
    ///
    /// Inside the history window only, like everything the walk writes: one past it may already
    /// have been pruned, and the sink would skip it anyway.
    private static func alreadyStored(_ entries: ArraySlice<WalkEntry>, cutoff: Date?) -> [MastodonStatus] {
        entries.compactMap { entry in
            if let cutoff, entry.createdAt < cutoff { return nil }
            return entry.status
        }
    }

    // MARK: - Reply parents

    /// The posts this page's replies answer, so each reply is written with its parent already on it.
    ///
    /// Before the commit rather than after it, so a reply never reaches the timeline without the
    /// post above it and then grows one — see ``ReplyParent``. The page itself is searched first,
    /// because a thread posted in parts arrives as replies to each other in the same page; that
    /// includes the statuses past the stop line, which are already stored and still in hand.
    ///
    /// Never throws. A parent that could not be fetched leaves its reply unanswered, the reply is
    /// written all the same, and `ReplyParentBackfill` asks again on a later run.
    private func replyParents(
        for statuses: [MastodonStatus],
        onPage page: [MastodonStatus],
        budget: IngestBudget
    ) async -> [String: ReplyParentLookup] {
        // Not for a post whose quote will take the slot: its parent would be fetched to be thrown
        // away.
        let parentIDs = Set(
            statuses.filter(ReplyParentResolver.needsReplyParent).compactMap { $0.displayStatus.inReplyToId }
        )
        guard !parentIDs.isEmpty else { return [:] }

        var known: [String: MastodonStatus] = [:]
        for status in page {
            // The displayed status, since that is what a reply names: nobody replies to the act of
            // boosting.
            let display = status.displayStatus
            known[display.id.rawValue] = display
        }

        return await ReplyParentResolver(client: client).resolve(
            parentIDs,
            known: known,
            hasTimeRemaining: budget.hasTimeRemaining
        )
    }

    // MARK: - Mapping

    /// Maps a status onto the store's shape.
    ///
    /// - Parameter replyParent: What to show above the post — the post it quotes or replies to —
    ///   or nil when nothing looked. See ``IngestedItem/replyParent``.
    /// - Parameter replySubscriptionID: The subscription the post was fetched for, when it was.
    ///
    /// Public for `StatusRefresh`, which writes a post fetched again through the same mapping.
    public func map(
        _ status: MastodonStatus,
        replyParent: ReplyParentLookup? = nil,
        replySubscriptionID: UUID? = nil
    ) -> IngestedItem {
        // A boost's own timestamp and id place it in the timeline, but the content and author
        // shown belong to the status it wraps.
        let display = status.displayStatus
        let itemID = SourceIdentifier.mastodonItem(accountID: accountID, statusID: status.id.rawValue)

        // `created_at` of the timeline entry serves as both keys. Mastodon exposes no separate
        // server-insertion time, and inventing one from local wall time would make ordering and
        // late-arrival detection disagree between devices.
        let millis = status.createdAt.millisecondsSinceEpoch
        let plainText = HTMLText.plainText(from: display.content)

        // A warned post keeps its warning as `title` and an empty excerpt, which is how the row
        // tells the two apart: it shows the post from `contentHTML` and prints the warning under
        // it. See `CachedItem.isBehindContentWarning`.
        let hasWarning = !display.spoilerText.isEmpty
        let listText = hasWarning ? display.spoilerText : plainText

        return IngestedItem(
            id: itemID,
            sourceID: SourceIdentifier.mastodonHome(accountID: accountID),
            accountID: accountID,
            folderName: nil,
            kind: .status,
            // Untruncated. A status has no title of its own — this *is* its text — and the
            // timeline shows it in full, so cutting it at 200 characters here made "show the whole
            // post" impossible however the row was written. Mastodon bounds post length itself.
            title: listText,
            authorName: display.account.bestDisplayName,
            authorHandle: display.account.acct,
            urlString: display.url ?? display.uri,
            contentHTML: display.content,
            excerpt: hasWarning ? "" : HTMLText.truncating(plainText, to: 320),
            // The post's own words even behind a warning, so a search for them finds it.
            bodyText: plainText,
            publishedAt: status.createdAt,
            sortKey: SortKey(millis: millis, id: itemID),
            ingestKey: SortKey(millis: millis, id: itemID),
            iconURLString: display.account.avatarURLString,
            attachments: display.mediaAttachments.compactMap(Self.attachment),
            // Read from the *displayed* status, like the counts and the media: a boost's wrapper
            // carries its own `sensitive` and it is not the one describing this media.
            isSensitive: display.sensitive,
            // Stored so the native detail view can render polls, custom emoji, media and boost
            // attribution without another round trip.
            mastodonPayload: try? JSONEncoder.mastodon.encode(status),
            // From the displayed status, like the media and the counts: a boost wrapper carries no
            // card of its own, so reading it from the outer status would drop the preview from
            // every boosted link in the timeline.
            linkCard: Self.linkCard(from: display.card),
            // From the displayed status as well: a boost wrapper has no poll of its own.
            poll: Self.poll(from: display.poll),
            // Taken from the displayed status, not the wrapper: a boost's own counts are always
            // zero, so reading them from the outer status would report every boosted post in the
            // timeline as having reached nobody.
            engagement: StatusEngagement(
                replyCount: display.repliesCount,
                reblogCount: display.reblogsCount,
                favouriteCount: display.favouritesCount,
                inReplyToStatusID: display.inReplyToId,
                // From the **wrapper**, which is the one exception to everything above coming from
                // the displayed status: the boost is the outer status, and its account is the only
                // place the booster's name exists.
                boostedByName: status.boostedBy?.bestDisplayName,
                // From the displayed status again: what the reader has favourited is the post, and
                // a boost wrapper's own flags are about the act of boosting.
                isFavourited: display.favourited,
                isReblogged: display.reblogged
            ),
            replyParent: replyParent,
            replySubscriptionID: replySubscriptionID,
            // The displayed post's ActivityPub id, the one name every instance gives it alike, so
            // another account's copy is recognised as the same post. From the displayed status: a
            // boost is someone sharing the post, and the reader following both sees one post twice.
            duplicateKey: display.uri,
            providerID: status.id.rawValue
        )
    }

    /// Maps Mastodon's preview card onto the store's shape.
    ///
    /// Shared with `StatusBackfill` for the same reason ``attachment(from:)`` is: it fills this in
    /// for rows written before the columns existed, and two copies of the mapping could disagree
    /// about what a card is.
    ///
    /// Returns nil for a card with nothing to show. Instances do produce those — a link whose
    /// target answered with no usable metadata still gets a `PreviewCard` with empty strings in it
    /// — and storing one would put an empty box under the post. Nil here and nil for "no card"
    /// are the same fact to a reader.
    public static func linkCard(from card: MastodonPreviewCard?) -> LinkCard? {
        guard let card else { return nil }
        let mapped = LinkCard(
            urlString: card.url,
            title: card.title,
            summary: card.description,
            imageURLString: card.image
        )
        return mapped.isShowable ? mapped : nil
    }

    /// Maps Mastodon's poll onto the store's shape.
    ///
    /// Shared with `StatusBackfill` and with the views, like ``linkCard(from:)``, so the list row
    /// and the reading pane cannot disagree about what a poll says.
    ///
    /// Nil for a poll with no id or no options. The first would be stored as the *no poll*
    /// sentinel anyway, and the second would draw an empty box under the post.
    public static func poll(from poll: MastodonPoll?) -> StatusPoll? {
        guard let poll, !poll.id.isEmpty, !poll.options.isEmpty else { return nil }
        return StatusPoll(
            id: poll.id,
            options: poll.options.map { StatusPoll.Option(title: $0.title, votes: $0.votesCount) },
            votesCount: poll.votesCount,
            isExpired: poll.expired,
            allowsMultiple: poll.multiple,
            expiresAt: poll.expiresAt
        )
    }

    /// Shared with `StatusBackfill`, which rebuilds attachments for rows written before they
    /// carried a preview URL, and with the views, which map a thread's statuses as they arrive
    /// from the network. One mapping, so none of them can disagree about what a thumbnail is —
    /// the view's own copy had no preview URL at all, which left every video in a conversation
    /// trying to draw its MP4 as a still image.
    public static func attachment(from media: MastodonMediaAttachment) -> Attachment? {
        // `url` is null while the server is still processing an upload. Storing a row with no URL
        // would give the detail view a permanently broken tile.
        guard let urlString = media.fullURLString, let url = URL(string: urlString) else { return nil }

        let original = media.meta?.original
        return Attachment(
            url: url,
            kind: kind(fromMastodonType: media.type),
            mimeType: media.type,
            describedAs: media.description,
            blurhash: media.blurhash,
            width: original?.width,
            height: original?.height,
            previewURLString: media.thumbnailURLString
        )
    }

    /// Maps Mastodon's own attachment type vocabulary, which is not a MIME type.
    private static func kind(fromMastodonType type: String) -> Attachment.Kind {
        switch type {
        case "image": .image
        case "video": .video
        case "gifv": .gifv
        case "audio": .audio
        default: .other
        }
    }
}
