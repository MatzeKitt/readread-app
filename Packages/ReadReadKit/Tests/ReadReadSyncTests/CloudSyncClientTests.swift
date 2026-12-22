import CloudKit
import Foundation
import ReadReadModel
import Testing

@testable import ReadReadSync

/// A record zone in memory. `CKRecord` itself works without iCloud; only containers do not.
private actor FakeCloudZone: CloudZone {

    var exists: Bool
    var saved: [CKRecord.ID: CKRecord] = [:]
    var saveSizes: [Int] = []

    /// The most records one save accepts, like CloudKit's own limit.
    var limit = 400
    var changesError: CKError.Code?
    var saveError: CKError.Code?
    var tokens: [Data?] = []

    init(exists: Bool = true) {
        self.exists = exists
    }

    func set(limit: Int = 400, changesError: CKError.Code? = nil, saveError: CKError.Code? = nil) {
        self.limit = limit
        self.changesError = changesError
        self.saveError = saveError
    }

    func insert(_ record: CKRecord) { saved[record.recordID] = record }

    func userID() throws -> String { "_user" }
    func create() { exists = true }

    func changes(since token: Data?) throws -> CloudZoneChanges {
        tokens.append(token)
        if let changesError { throw CKError(changesError) }
        guard exists else { throw CKError(.zoneNotFound) }
        return CloudZoneChanges(records: Array(saved.values), changeToken: Data("next".utf8), hasMore: false)
    }

    func save(_ records: [CKRecord]) throws {
        if let saveError { throw CKError(saveError) }
        guard records.count <= limit else { throw CKError(.limitExceeded) }
        saveSizes.append(records.count)
        for record in records { saved[record.recordID] = record }
    }
}

@Suite("CloudSyncClient")
struct CloudSyncClientTests {

    private func record(_ id: String, deleted: Bool = false, payload: String = "{}") -> SyncPushRecord {
        SyncPushRecord(collection: .readLater, id: id, deleted: deleted, payload: payload)
    }

    @Test("Records come back the way they were stored")
    func roundTrip() async throws {
        let client = CloudSyncClient(zone: FakeCloudZone())
        // Longer than a CloudKit record name may be, and not ASCII.
        let longID = "freshrss:" + String(repeating: "ä", count: 300)
        try await client.store([record(longID, payload: #"{"a":1}"#), record("gone", deleted: true, payload: "named")])

        let page = try await client.pull(after: SyncPullCursor())
        let live = try #require(page.records.first { $0.id == longID })
        let tombstone = try #require(page.records.first { $0.id == "gone" })

        #expect(live.collection == .readLater)
        #expect(live.payload == #"{"a":1}"#)
        #expect(!live.deleted)
        // An account's tombstone says which account it is for, so it must keep its payload.
        #expect(tombstone.deleted)
        #expect(tombstone.payload == "named")
        #expect(page.changeToken == Data("next".utf8))
    }

    @Test("A record name is valid and depends on the collection")
    func recordNames() {
        let first = CloudSyncClient.cloudRecord(SyncPushRecord(collection: .filter, id: "ü", payload: ""))
        let same = CloudSyncClient.cloudRecord(SyncPushRecord(collection: .filter, id: "ü", payload: "x"))
        let other = CloudSyncClient.cloudRecord(SyncPushRecord(collection: .account, id: "ü", payload: ""))

        #expect(first.recordID == same.recordID)
        #expect(first.recordID != other.recordID)
        #expect(first.recordID.recordName.utf8.count == 64)
    }

    @Test("The first pull creates the zone")
    func createsZone() async throws {
        let zone = FakeCloudZone(exists: false)
        let page = try await CloudSyncClient(zone: zone).pull(after: SyncPullCursor())

        #expect(page.records.isEmpty)
        #expect(!page.hasMore)
        #expect(await zone.exists)
    }

    @Test("A zone that vanished means starting over, not an empty page")
    func vanishedZone() async throws {
        let client = CloudSyncClient(zone: FakeCloudZone(exists: false))
        await #expect(throws: SyncError.cursorExpired) {
            try await client.pull(after: SyncPullCursor(changeToken: Data("old".utf8)))
        }
    }

    @Test("A batch CloudKit finds too large is split")
    func splitsBatches() async throws {
        let zone = FakeCloudZone()
        await zone.set(limit: 60)
        try await CloudSyncClient(zone: zone).store((0..<250).map { record("\($0)") })

        #expect(await zone.saved.count == 250)
        #expect(await zone.saveSizes.allSatisfy { $0 <= 60 })
    }

    @Test("A single record that is too large is rejected for good")
    func rejectsOversizedRecord() async throws {
        let zone = FakeCloudZone()
        await zone.set(limit: 0)
        await #expect {
            try await CloudSyncClient(zone: zone).store([record("big")])
        } throws: { error in
            if case SyncError.rejected = error { true } else { false }
        }
    }

    @Test("A record from a newer version is skipped")
    func skipsUnknownCollections() async throws {
        let zone = FakeCloudZone()
        let unknown = CloudSyncClient.cloudRecord(record("x"))
        unknown[CloudSyncClient.Field.collection] = "somethingNew"
        await zone.insert(unknown)
        await zone.insert(CloudSyncClient.cloudRecord(record("known")))

        let page = try await CloudSyncClient(zone: zone).pull(after: SyncPullCursor())
        #expect(page.records.map(\.id) == ["known"])
    }

    @Test("CloudKit's errors become ones the reader can be told about", arguments: [
        (CKError.Code.notAuthenticated, SyncError.iCloud(.notSignedIn)),
        (.quotaExceeded, .iCloud(.storageFull)),
        (.userDeletedZone, .iCloud(.dataDeleted)),
        (.changeTokenExpired, .cursorExpired),
        (.networkUnavailable, .iCloud(.failed(code: CKError.Code.networkUnavailable.rawValue))),
    ])
    func translatesErrors(code: CKError.Code, expected: SyncError) {
        #expect(CloudSyncClient.translate(CKError(code)) as? SyncError == expected)
    }
}
