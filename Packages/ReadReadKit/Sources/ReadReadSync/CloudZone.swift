import CloudKit
import Foundation

/// One page of changes from a record zone.
struct CloudZoneChanges: Sendable {
    var records: [CKRecord]

    /// The archived `CKServerChangeToken` to continue from.
    var changeToken: Data
    var hasMore: Bool
}

/// The few things ``CloudSyncClient`` needs from CloudKit.
///
/// A protocol so that what the client makes of records and errors can be tested. CloudKit itself
/// only works in a signed app on a device with an iCloud account.
protocol CloudZone: Sendable {

    /// Identifies the signed-in iCloud account to this app only.
    func userID() async throws -> String
    func create() async throws
    func changes(since token: Data?) async throws -> CloudZoneChanges

    /// Stores records, overwriting whatever is there. Throws if any of them was not stored.
    func save(_ records: [CKRecord]) async throws
}

/// The app's zone in the reader's private CloudKit database.
///
/// A zone of its own rather than the default one, because only a custom zone can say what changed
/// since the last time it was asked.
actor PrivateCloudZone: CloudZone {

    private let container: CKContainer

    /// Kept, because every sync run asks and the answer only changes with the iCloud account.
    private var cachedUserID: String?
    private var isObservingAccount = false

    /// Only to be made when ``ICloudAccess/isSupported`` is true; anything else ends the process.
    init() {
        container = CKContainer(identifier: ICloudAccess.containerIdentifier)
    }

    /// Makes requests to the private database that are sent right away and give up soon.
    ///
    /// CloudKit's defaults suit work that may finish whenever it likes. A reading position is
    /// wanted now, and offline a run has to fail rather than hold up the ones after it.
    ///
    /// The database is only good inside `requests`. Kept for later, it has lost its container, and
    /// everything asked of it fails without being sent.
    private func withDatabase<Value: Sendable>(
        _ requests: @Sendable (CKDatabase) async throws -> Value
    ) async throws -> Value {
        let configuration = CKOperation.Configuration()
        configuration.qualityOfService = .userInitiated
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 60
        return try await container.privateCloudDatabase.configuredWith(
            configuration: configuration,
            body: requests
        )
    }

    func userID() async throws -> String {
        if !isObservingAccount {
            isObservingAccount = true
            // Never removed: there is one of these, and it lives as long as the app.
            _ = NotificationCenter.default.addObserver(
                forName: .CKAccountChanged,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                Task { await self?.forgetUser() }
            }
        }
        if let cachedUserID { return cachedUserID }

        let id = try await container.userRecordID().recordName
        cachedUserID = id
        return id
    }

    private func forgetUser() {
        cachedUserID = nil
    }

    func create() async throws {
        try await withDatabase { database in
            let zone = CKRecordZone(zoneID: CloudSyncClient.zoneID)
            let (saved, _) = try await database.modifyRecordZones(saving: [zone], deleting: [])
            for result in saved.values { _ = try result.get() }
        }
    }

    func changes(since token: Data?) async throws -> CloudZoneChanges {
        let previous = try token.flatMap {
            try NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: $0)
        }
        return try await withDatabase { database in
            let page = try await database.recordZoneChanges(
                inZoneWith: CloudSyncClient.zoneID,
                since: previous
            )
            return CloudZoneChanges(
                // A record that failed to arrive fails the page. The token would otherwise move
                // past it, and it would never be fetched again.
                records: try page.modificationResultsByID.values.map { try $0.get().record },
                changeToken: try NSKeyedArchiver.archivedData(
                    withRootObject: page.changeToken,
                    requiringSecureCoding: true
                ),
                hasMore: page.moreComing
            )
        }
    }

    func save(_ records: [CKRecord]) async throws {
        // `changedKeys` on records made from scratch overwrites without asking for the stored
        // version first. That is the server's behavior too: the merge has already happened on this
        // device, and the last push wins.
        let saved = try await withDatabase { database in
            try await database.modifyRecords(
                saving: records,
                deleting: [],
                savePolicy: .changedKeys,
                atomically: true
            ).saveResults
        }

        // In an atomic save, every record next to the one that failed reports `batchRequestFailed`.
        // Only the other error says what went wrong.
        var failure: (any Error)?
        for result in saved.values {
            guard case .failure(let error) = result else { continue }
            if (error as? CKError)?.code != .batchRequestFailed { throw error }
            failure = error
        }
        if let failure { throw failure }
    }
}
