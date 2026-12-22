import CloudKit
import CryptoKit
import Foundation
import ReadReadModel

/// Syncs through the reader's private iCloud database.
///
/// The same dumb store as the self-hosted server: a record is a collection, an id and an opaque
/// payload, and every merge decision stays in ``SyncStore``. Deletions are kept as records with a
/// flag, not deleted from CloudKit, because an account's tombstone has to carry the account it is
/// for. See ``SyncOutbox/recordAccountDeletion(_:in:)``.
///
/// Not SwiftData's own CloudKit mirroring, which would upload the whole article cache and does not
/// allow the unique constraints the store is built on.
public actor CloudSyncClient: SyncTransport {

    static let zoneID = CKRecordZone.ID(zoneName: "ReadRead", ownerName: CKCurrentUserDefaultName)

    /// The record type and its fields. `Config/CloudKit.ckdb` declares the same for the CloudKit
    /// console, and has to follow any change here.
    static let recordType = "SyncRecord"
    enum Field {
        static let collection = "collection"
        /// Not `recordID`, which CloudKit reserves and refuses by raising an exception.
        static let id = "syncID"
        static let payload = "payload"
        static let isDeletion = "isDeletion"
    }

    /// CloudKit takes at most 400 records in one request, and at most a megabyte or two. Half as
    /// many leaves room for saved articles, and a batch that is still too large is split.
    private static let batchSize = 200

    private let zone: any CloudZone

    /// Only to be called when ``ICloudAccess/isSupported`` is true.
    public init() {
        zone = PrivateCloudZone()
    }

    init(zone: any CloudZone) {
        self.zone = zone
    }

    /// CloudKit reports no server time with a reply, so there is nothing to compare with.
    public var lastClockSkew: TimeInterval? { nil }

    static let identityPrefix = "iCloud:"

    /// Whether a stored provider identity is an iCloud account's.
    public static func isIdentity(_ identity: String?) -> Bool {
        identity?.hasPrefix(identityPrefix) ?? false
    }

    public func identity() async throws -> String {
        do {
            return Self.identityPrefix + (try await zone.userID())
        } catch {
            throw Self.translate(error)
        }
    }

    // MARK: - Pulling

    public func pull(after cursor: SyncPullCursor) async throws -> SyncChangesPage {
        let changes: CloudZoneChanges
        do {
            changes = try await zone.changes(since: cursor.changeToken)
        } catch let error as CKError where error.code == .zoneNotFound && cursor.changeToken == nil {
            // The first device to sync. An empty zone has nothing to pull, and creating it here
            // means the push that follows has somewhere to go.
            do {
                try await zone.create()
            } catch {
                throw Self.translate(error)
            }
            return SyncChangesPage(records: [], maxRevision: 0, hasMore: false)
        } catch {
            throw Self.translate(error)
        }

        return SyncChangesPage(
            // CloudKit returns a page unordered. Oldest first, as the server does it.
            records: changes.records.compactMap(Self.syncRecord).sorted { $0.updatedAt < $1.updatedAt },
            maxRevision: 0,
            hasMore: changes.hasMore,
            changeToken: changes.changeToken
        )
    }

    // MARK: - Pushing

    public func store(_ records: [SyncPushRecord]) async throws {
        var rest = records[...]
        while !rest.isEmpty {
            try await save(Array(rest.prefix(Self.batchSize)))
            rest = rest.dropFirst(Self.batchSize)
        }
    }

    private func save(_ records: [SyncPushRecord]) async throws {
        do {
            try await zone.save(records.map(Self.cloudRecord))
        } catch let error as CKError where error.code == .limitExceeded {
            // One record that is too large on its own will never fit.
            guard records.count > 1 else {
                throw SyncError.rejected("A \(records[0].collection.rawValue) record is too large for iCloud")
            }
            let half = records.count / 2
            try await save(Array(records.prefix(half)))
            try await save(Array(records.dropFirst(half)))
        } catch let error as SyncError {
            // From one of the halves above, already translated.
            throw error
        } catch {
            throw Self.translate(error)
        }
    }

    // MARK: - Translating

    static func cloudRecord(_ record: SyncPushRecord) -> CKRecord {
        let id = CKRecord.ID(recordName: recordName(for: record), zoneID: zoneID)
        let result = CKRecord(recordType: recordType, recordID: id)
        result[Field.collection] = record.collection.rawValue
        result[Field.id] = record.id
        result[Field.payload] = record.payload
        result[Field.isDeletion] = record.deleted ? 1 : 0
        return result
    }

    /// A CloudKit record name for a sync record, the same on every device.
    ///
    /// Hashed, because a name may only have 255 ASCII characters, and an item's id contains
    /// whatever its feed made up. The real id travels in a field.
    private static func recordName(for record: SyncPushRecord) -> String {
        let key = PendingChange.key(collection: record.collection, recordID: record.id)
        return SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// `nil` for a record this version cannot read, such as a collection added by a newer one.
    /// Failing the page over it would stop this device from syncing until it is updated.
    static func syncRecord(_ record: CKRecord) -> SyncRecord? {
        guard
            record.recordType == recordType,
            let rawCollection = record[Field.collection] as? String,
            let collection = SyncCollection(rawValue: rawCollection),
            let id = record[Field.id] as? String
        else { return nil }

        return SyncRecord(
            collection: collection,
            id: id,
            revision: 0,
            deleted: (record[Field.isDeletion] as? Int ?? 0) != 0,
            // The time of the save, by Apple's clock.
            updatedAt: Int((record.modificationDate ?? .distantPast).timeIntervalSince1970 * 1000),
            payload: record[Field.payload] as? String ?? ""
        )
    }

    /// Turns a CloudKit failure into terms the sync layer can act on.
    static func translate(_ error: any Error) -> any Error {
        guard let error = error as? CKError else { return error }

        return switch error.code {
        case .operationCancelled: CancellationError()
        case .notAuthenticated: SyncError.iCloud(.notSignedIn)
        case .quotaExceeded: SyncError.iCloud(.storageFull)
        case .userDeletedZone: SyncError.iCloud(.dataDeleted)
        // Without a token the zone is created instead, see `pull(after:)`. With one, the zone
        // this device knew is gone, and so is everything it had been told about it.
        case .changeTokenExpired, .zoneNotFound: SyncError.cursorExpired
        default: SyncError.iCloud(.failed(code: error.errorCode))
        }
    }
}
