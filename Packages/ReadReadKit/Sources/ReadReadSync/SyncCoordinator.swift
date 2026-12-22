import Foundation
import ReadReadModel
import ReadReadSupport

/// What one sync run did.
public struct SyncOutcome: Sendable, Equatable {

    public var pulledRecords: Int
    public var appliedRecords: Int
    public var pushedRecords: Int
    public var pagesPulled: Int

    /// Whether the pull reached the end of the server's changes.
    public var isComplete: Bool

    /// Which collections the pull actually changed locally.
    ///
    /// Reported because applying a record is not always the end of the work: a pulled filter rule
    /// has to be re-applied across the cache before it hides anything, and only the caller has
    /// somewhere to run that.
    public var changedCollections: Set<SyncCollection>

    /// Accounts this run removed because another device removed them.
    ///
    /// Their Keychain items have already been forgotten by the time this is returned — that is the
    /// run's own doing, not a job left for the caller. It is reported because it is the one account
    /// change that is not undoable and not visible in a diff of the list: naming the ids is what
    /// makes it assertable, and what gives a caller somewhere to hang a "signed out of N accounts"
    /// notice if one is ever wanted.
    public var removedAccountIDs: Set<UUID>

    public init(
        pulledRecords: Int = 0,
        appliedRecords: Int = 0,
        pushedRecords: Int = 0,
        pagesPulled: Int = 0,
        isComplete: Bool = false,
        changedCollections: Set<SyncCollection> = [],
        removedAccountIDs: Set<UUID> = []
    ) {
        self.pulledRecords = pulledRecords
        self.appliedRecords = appliedRecords
        self.pushedRecords = pushedRecords
        self.pagesPulled = pagesPulled
        self.isComplete = isComplete
        self.changedCollections = changedCollections
        self.removedAccountIDs = removedAccountIDs
    }
}

/// Runs sync: pull, then push, with whichever provider it was last told to use.
///
/// An actor holding one in-flight task, so a timer tick during a manual sync joins the running run
/// instead of starting a second one. Two concurrent runs would both drain the same outbox and push
/// the same records twice.
public actor SyncCoordinator {

    private var client: any SyncTransport
    private let store: SyncStore

    /// Maximum pages one run will pull, so a device returning after a long absence drains across
    /// several runs rather than holding a single request open indefinitely.
    private let maxPagesPerRun: Int

    /// Whose positions a move to a new provider uploads.
    private let deviceID: String

    /// Where an account removed by sync has its credentials forgotten.
    ///
    /// Here rather than in `SyncStore` because the store is a `@ModelActor` over the SwiftData
    /// container and has no business holding the Keychain, and because injecting it is what lets a
    /// test watch the purge happen without touching the real one.
    private let connections: AccountConnections

    private var inFlight: Task<SyncOutcome, any Error>?

    public init(
        client: any SyncTransport,
        store: SyncStore,
        maxPagesPerRun: Int = 20,
        connections: AccountConnections = AccountConnections(),
        deviceID: String = DeviceIdentity.current.id
    ) {
        self.client = client
        self.store = store
        self.maxPagesPerRun = maxPagesPerRun
        self.connections = connections
        self.deviceID = deviceID
    }

    /// Chooses the provider for the runs that start from now on. One in progress keeps its own.
    public func use(_ client: any SyncTransport) {
        self.client = client
    }

    /// Runs a sync, joining one already in progress.
    public func sync() async throws -> SyncOutcome {
        if let inFlight {
            return try await inFlight.value
        }

        let task = Task<SyncOutcome, any Error> { [client, store, maxPagesPerRun, connections, deviceID] in
            func run() async throws -> SyncOutcome {
                try await Self.run(
                    client: client,
                    store: store,
                    maxPages: maxPagesPerRun,
                    connections: connections,
                    deviceID: deviceID
                )
            }

            do {
                return try await run()
            } catch SyncError.cursorExpired {
                // Nothing here needs the reader: starting over merges what the provider has with
                // what is on this device. Once, so a provider that keeps saying it cannot loop.
                try await store.forgetProvider()
                return try await run()
            } catch SyncError.iCloud(.dataDeleted) {
                // Ready to upload everything again, should the reader turn sync back on.
                try await store.forgetProvider()
                throw SyncError.iCloud(.dataDeleted)
            }
        }
        inFlight = task
        defer { inFlight = nil }

        do {
            return try await task.value
        } catch {
            try? await store.recordFailure(String(describing: error))
            throw error
        }
    }

    /// Pull first, then push.
    ///
    /// This order is deliberate. Pulling first means a local change is merged against the newest
    /// server state before being sent, so the outbox is never pushing on top of a state it has not
    /// seen. It also means a conflicting remote change is visible to the user before their own
    /// edit overwrites it.
    private static func run(
        client: any SyncTransport,
        store: SyncStore,
        maxPages: Int,
        connections: AccountConnections,
        deviceID: String
    ) async throws -> SyncOutcome {
        var outcome = SyncOutcome()

        let identity = try await client.identity()
        let isFirstRun = try await store.prepare(for: identity)
        var remote: [String: SyncStore.RemoteRecord] = [:]

        // MARK: Pull
        var cursor = try await store.cursor()
        var isComplete = false

        // A first run has no page limit: it has to see everything the provider holds to know what
        // is missing there, and starts from the beginning again if it does not get to the end.
        for _ in 0..<(isFirstRun ? Int.max : maxPages) {
            try Task.checkCancellation()

            let page = try await client.pull(after: cursor)
            outcome.pagesPulled += 1
            outcome.pulledRecords += page.records.count
            if isFirstRun {
                for record in page.records {
                    let key = PendingChange.key(collection: record.collection, recordID: record.id)
                    remote[key] = SyncStore.RemoteRecord(record)
                }
            }
            let result = try await store.applyReportingCollections(page, isFirstRun: isFirstRun)
            outcome.appliedRecords += result.applied
            outcome.changedCollections.formUnion(result.collections)
            outcome.removedAccountIDs.formUnion(result.removedAccountIDs)

            // An account removed on another device leaves its password or OAuth token here, keyed
            // by an id nothing names any more. Forgotten as the page is applied rather than at the
            // end of the run, so a run that fails half way through has still cleaned up what it
            // actually deleted.
            for id in result.removedAccountIDs {
                try? await connections.forgetCredentials(forAccountID: id)
            }

            // Read the cursor back from the store rather than trusting the page: `apply` advances
            // a revision monotonically, so it cannot go backwards even if a server replied oddly.
            let advanced = try await store.cursor()

            if !page.hasMore {
                isComplete = true
                break
            }
            // A page that claims more but does not move the cursor would loop forever. Stopping is
            // the safe response: the next run retries from the same place.
            guard advanced != cursor else {
                isComplete = false
                break
            }
            cursor = advanced
        }
        outcome.isComplete = isComplete

        // Between the two halves, because by now a reply has certainly been seen and the push may
        // yet throw. Recorded on every run rather than only when it is bad: a reader looking at
        // this screen wants to know the clock has been checked, and a stale figure that was fine
        // last week says nothing about today.
        if let skew = await client.lastClockSkew {
            try? await store.recordClockSkew(skew)
        }

        if isFirstRun, isComplete {
            try await store.adopt(identity, remote: remote, deviceID: deviceID)
        }

        // MARK: Push
        outcome.pushedRecords = try await push(client: client, store: store)

        // Note: the push response's `maxRevision` is deliberately *not* stored as the pull cursor.
        // Another device may hold a lower revision this device has not pulled, and adopting it
        // would skip that change permanently.
        return outcome
    }

    /// Sends whatever the outbox holds, one request per collection.
    ///
    /// ## Why not one request for everything
    ///
    /// The server applies a push as one transaction and rejects it whole, and a rejection drops
    /// every record that was in it — it will fail identically on retry. That is right for a
    /// malformed record and badly wrong for a *collection the server does not know yet*, which is
    /// what every new collection is until the server is updated: a single reply subscription in
    /// the batch took every reading position and Read Later change queued beside it down too.
    ///
    /// Split by collection, a server that refuses one collection can only lose that collection's
    /// records. The cost is a request per collection that has something queued, which is one
    /// request on nearly every run — positions are the only thing written while reading.
    ///
    /// A rejection does not stop the other collections going out; any other failure does, because
    /// a server that is down or unreachable for one request is down for the next as well.
    ///
    /// - Returns: How many records left the device.
    @discardableResult
    private static func push(client: any SyncTransport, store: SyncStore) async throws -> Int {
        let pending = try await store.pendingPushRecords()
        guard !pending.isEmpty else { return 0 }

        let batches = SyncCollection.allCases.compactMap { collection -> [SyncPushRecord]? in
            let batch = pending.filter { $0.collection == collection }
            return batch.isEmpty ? nil : batch
        }

        var pushed = 0
        var rejection: SyncError?

        for batch in batches {
            do {
                try await client.store(batch)
                try await store.clearPending(batch)
                pushed += batch.count
            } catch let error as SyncError {
                // A rejection is permanent — the record is malformed, or its collection unknown to
                // the server, and will fail identically forever — so it is dropped rather than left
                // to block everything queued behind it.
                if case .rejected = error {
                    try await store.failPending(batch, permanent: true)
                    rejection = rejection ?? error
                    continue
                }
                // Kept however often it fails. A full iCloud storage can stay full for weeks, and
                // the changes made in that time still have to arrive once there is room.
                if case .iCloud = error { throw error }
                try await store.failPending(batch, permanent: false)
                throw error
            } catch let error as CancellationError {
                // Cut off, not refused, so it does not count against the records.
                throw error
            } catch {
                try await store.failPending(batch, permanent: false)
                throw error
            }
        }

        // Thrown after the other collections have gone out, so it is still reported.
        if let rejection { throw rejection }
        return pushed
    }

    /// Pushes what is queued **without pulling first**, for the moment the app is leaving.
    ///
    /// ## Why the pull-first rule gives way here, and only here
    ///
    /// A full run pulls first so a local change is merged against the newest server state before
    /// being sent. That rule is about what the reader sees: a conflicting remote change reaches
    /// them before their own edit goes over the top of it. Leaving the app is the one moment there
    /// is nobody to show it to, and a pull is also the slow half of a run — on the way out the time
    /// is not there to spend.
    ///
    /// Nothing is lost by skipping it. Positions are per-device rows that cannot conflict at all;
    /// every other record is last-write-wins against a store this device pulls in full the next
    /// time it opens. The record being sent is the same record either way — the only difference is
    /// whether it leaves now or sits in the outbox until this device is next launched, which can be
    /// days, and during which the other device is read with no idea where this one stopped.
    ///
    /// Joins a run already in flight rather than pushing beside it, so the same records are not
    /// sent twice, and then pushes anyway: a run that finished before the last fold was written has
    /// not sent it.
    ///
    /// - Returns: How many records left the device.
    @discardableResult
    public func pushPending() async throws -> Int {
        if let inFlight {
            // Its failure is not this call's to report. Whatever it left queued is picked up below.
            _ = try? await inFlight.value
        }
        return try await Self.push(client: client, store: store)
    }
}
