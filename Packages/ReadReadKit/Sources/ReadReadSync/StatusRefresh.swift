import Foundation
import MastodonAPI
import ReadReadModel
import ReadReadSupport
import SwiftData

/// Fetches the post being read again, and writes what changed onto its row.
///
/// The timeline walk never fetches a stored post again, so without this the reading pane shows a
/// post as it was when it arrived: its counts, the reader's Like and Boost state as of then, its
/// poll's first few votes, its text before any edit. Opening a post is when those matter most, and
/// one request per opened post is cheap.
///
/// Only a post that has been open for a moment is asked about — see the reading pane — so arrowing
/// through the timeline does not send a request per post passed.
public struct StatusRefresh: Sendable {

    private let container: ModelContainer
    private let connections: AccountConnections

    public init(container: ModelContainer, connections: AccountConnections = AccountConnections()) {
        self.container = container
        self.connections = connections
    }

    /// Fetches one stored post again and updates its row.
    ///
    /// Off the main actor, deliberately: connecting reads the account's token from the Keychain,
    /// which can block behind a system prompt.
    ///
    /// - Returns: Whether the row changed. False for a post that is gone from the server — its row
    ///   is left as it was, since the reader may still want to read it — and for a row without a
    ///   payload, which has no id to ask for.
    @concurrent
    @discardableResult
    public func refresh(itemID: String) async throws -> Bool {
        let context = ModelContext(container)
        var descriptor = FetchDescriptor<CachedItem>(predicate: #Predicate { $0.id == itemID })
        descriptor.fetchLimit = 1
        guard
            let row = try context.fetch(descriptor).first,
            row.kind == .status,
            let payload = row.mastodonPayload,
            let stored = try? JSONDecoder.mastodon.decode(MastodonStatus.self, from: payload)
        else { return false }

        let accountID = row.accountID
        var accountDescriptor = FetchDescriptor<AccountRecord>(predicate: #Predicate { $0.id == accountID })
        accountDescriptor.fetchLimit = 1
        guard
            let account = try context.fetch(accountDescriptor).first,
            account.isEnabled,
            case .mastodon(_, let client) = try connections.connect(account)
        else { return false }

        // The user's filter rules apply here as in a refresh: an edit can change whether a rule
        // hides the post.
        let engine = FilterEngine(try context.fetch(FetchDescriptor<FilterRule>()))
        var evaluator: SwiftDataIngestSink.FilterEvaluator?
        if !engine.isEmpty {
            evaluator = { subject in engine.hides(subject) }
        }

        // The row's own status, not the displayed one: a boost is stored under the boost's id, and
        // asking for that returns the wrapper with the boosted post inside it, which maps back onto
        // the same row.
        let requestedAt = Date()
        guard let fresh = try await client.status(stored.id) else { return false }

        let sink = SwiftDataIngestSink(modelContainer: container)
        // Never seeds a position: this writes no new rows, and seeding is for new scopes.
        await sink.configure(deviceID: DeviceIdentity.current.id, maySeedMarkers: false, shouldHide: evaluator)
        let planner = MastodonIngestPlanner(client: client, sink: sink, accountID: accountID)
        return try await sink.refresh(items: [planner.map(fresh)], requestedAt: requestedAt) > 0
    }
}
