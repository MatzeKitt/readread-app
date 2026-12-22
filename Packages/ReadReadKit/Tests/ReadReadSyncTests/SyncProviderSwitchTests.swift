import Foundation
import ReadReadModel
import ReadReadSupport
import SwiftData
import Testing

@testable import ReadReadSync

/// A sync provider in memory, to be shared by several devices.
///
/// Pages by change token like CloudKit, one record at a time so that every pull has several pages.
private actor FakeProvider: SyncTransport {

    let name: String
    private(set) var log: [SyncRecord] = []
    private(set) var pushed: [SyncPushRecord] = []
    private var pullError: SyncError?
    private var pushError: SyncError?
    private var pagesBeforeError = 0
    private var errorRepeats = false

    init(_ name: String) { self.name = name }

    var lastClockSkew: TimeInterval? { nil }

    func identity() -> String { name }

    /// Fails one pull, after `pages` that worked.
    func failPull(with error: SyncError, afterPages pages: Int = 0, repeatedly: Bool = false) {
        pullError = error
        pagesBeforeError = pages
        errorRepeats = repeatedly
    }

    func failPushes(with error: SyncError?) { pushError = error }

    func put(_ record: SyncPushRecord, at date: Date) {
        log.removeAll { $0.collection == record.collection && $0.id == record.id }
        log.append(SyncRecord(
            collection: record.collection,
            id: record.id,
            revision: 0,
            deleted: record.deleted,
            updatedAt: Int(date.timeIntervalSince1970 * 1000),
            payload: record.payload
        ))
    }

    func live(_ collection: SyncCollection) -> [String] {
        log.filter { $0.collection == collection && !$0.deleted }.map(\.id).sorted()
    }

    func forgetPushed() { pushed = [] }

    func pull(after cursor: SyncPullCursor) throws -> SyncChangesPage {
        if let error = pullError {
            if pagesBeforeError == 0 {
                if !errorRepeats { pullError = nil }
                throw error
            }
            pagesBeforeError -= 1
        }
        let position = cursor.changeToken.flatMap { Int(String(decoding: $0, as: UTF8.self)) } ?? 0
        let end = min(position + 1, log.count)
        return SyncChangesPage(
            records: position < end ? Array(log[position..<end]) : [],
            maxRevision: 0,
            hasMore: end < log.count,
            changeToken: Data(String(end).utf8)
        )
    }

    func store(_ records: [SyncPushRecord]) throws {
        if let pushError { throw pushError }
        pushed += records
        for record in records { put(record, at: .now) }
    }
}

/// Moving between providers. The outbox only holds what has not been sent yet, so on its own it
/// would leave a new provider without everything the old one already has.
@Suite("Switching sync providers")
struct SyncProviderSwitchTests {

    private struct Device {
        let container: ModelContainer
        let store: SyncStore
        let coordinator: SyncCoordinator
        let id: String

        init(_ id: String, provider: any SyncTransport, maxPages: Int = 20) throws {
            self.id = id
            container = try ReadReadStore.inMemoryContainer()
            store = SyncStore(modelContainer: container)
            coordinator = SyncCoordinator(
                client: provider,
                store: store,
                maxPagesPerRun: maxPages,
                deviceID: id
            )
        }

        var context: ModelContext { ModelContext(container) }

        func filters() throws -> [String] {
            try context.fetch(FetchDescriptor<FilterRule>()).map(\.pattern).sorted()
        }
    }

    private let day: TimeInterval = 86_400

    /// Copies of a filter on two devices share the date it was created on.
    private let createdAt = Date(timeIntervalSince1970: 1_700_000_000)

    /// Saves without queueing, which is the state of everything already sent to the old provider.
    @discardableResult
    private func addFilter(_ pattern: String, id: UUID = UUID(), updatedAt: Date = .now, to device: Device) throws -> UUID {
        let context = device.context
        let rule = FilterRule(id: id, pattern: pattern, createdAt: createdAt)
        rule.updatedAt = updatedAt
        context.insert(rule)
        try context.save()
        return id
    }

    private func filterRecord(_ pattern: String, id: UUID, updatedAt: Date) throws -> SyncPushRecord {
        let rule = FilterRule(id: id, pattern: pattern, createdAt: createdAt)
        rule.updatedAt = updatedAt
        return SyncPushRecord(
            collection: .filter,
            id: id.uuidString,
            payload: try SyncPayloadCoding.encodeToString(FilterPayload(rule))
        )
    }

    @Test("Everything on the device is uploaded, but only its own positions")
    func uploadsEverything() async throws {
        let cloud = FakeProvider("cloud")
        let device = try Device("mac", provider: cloud)
        let context = device.context
        let account = AccountRecord(
            kind: .mastodon, displayName: "A", serverURLString: "https://a.example", username: "a"
        )
        context.insert(account)
        context.insert(PositionMark(scope: .all, deviceID: "mac"))
        context.insert(PositionMark(scope: .all, deviceID: "phone"))
        context.insert(ReadLaterEntry(
            itemID: "item", sourceID: "s", accountID: account.id, kind: .article, title: "T",
            sourceTitle: "S", publishedAt: .now, sortKey: SortKey(millis: 1, id: "item")
        ))
        context.insert(ReplySubscription(
            accountID: account.id, statusID: "1", statusURLString: "https://a.example/1", title: "R"
        ))
        try context.save()
        try addFilter("spoiler", to: device)

        try await device.coordinator.sync()

        #expect(await cloud.live(.position) == [PositionMark.key(scope: .all, deviceID: "mac")])
        #expect(await cloud.live(.readLater) == ["item"])
        #expect(await cloud.live(.account) == [account.id.uuidString])
        #expect(await cloud.live(.filter).count == 1)
        #expect(await cloud.live(.replySubscription).count == 1)
    }

    @Test("It happens once, not on every run")
    func uploadsOnce() async throws {
        let cloud = FakeProvider("cloud")
        let device = try Device("mac", provider: cloud)
        try addFilter("spoiler", to: device)

        try await device.coordinator.sync()
        await cloud.forgetPushed()
        try await device.coordinator.sync()

        #expect(await cloud.pushed.isEmpty)
    }

    @Test("A store from before iCloud goes on with the server as before")
    func existingServerIsNotANewProvider() async throws {
        let server = FakeProvider(SyncClient.identity)
        let device = try Device("mac", provider: server)
        try addFilter("already sent", to: device)

        try await device.coordinator.sync()

        #expect(await server.pushed.isEmpty)
    }

    @Test("What another device uploaded first is merged, the newer version winning on both sides")
    func mergesByDate() async throws {
        let cloud = FakeProvider("cloud")
        let device = try Device("mac", provider: cloud)
        let newerThere = UUID()
        let newerHere = UUID()
        let now = Date.now
        try addFilter("old here", id: newerThere, updatedAt: now - 2 * day, to: device)
        try addFilter("new here", id: newerHere, updatedAt: now, to: device)
        await cloud.put(try filterRecord("new there", id: newerThere, updatedAt: now - day), at: now - day)
        await cloud.put(try filterRecord("old there", id: newerHere, updatedAt: now - day), at: now - day)

        // Queued long ago and never sent, as on a device that never had a server.
        try await device.store.enqueue(
            collection: .filter,
            recordID: newerThere.uuidString,
            payload: try filterRecord("old here", id: newerThere, updatedAt: now - 2 * day).payload
        )

        try await device.coordinator.sync()

        #expect(try device.filters() == ["new here", "new there"])
        #expect(await cloud.pushed.map(\.id) == [newerHere.uuidString])
    }

    @Test("A deletion the provider remembers does not remove what was added again later")
    func olderTombstone() async throws {
        let cloud = FakeProvider("cloud")
        let device = try Device("mac", provider: cloud)
        let now = Date.now

        func account(_ name: String, createdAt: Date) -> AccountRecord {
            let record = AccountRecord(
                kind: .mastodon, displayName: name, serverURLString: "https://\(name).example", username: name
            )
            record.createdAt = createdAt
            return record
        }
        let context = device.context
        let readded = account("readded", createdAt: now)
        let removed = account("removed", createdAt: now - 2 * day)
        for record in [readded, removed] {
            context.insert(record)
            await cloud.put(
                SyncPushRecord(
                    collection: .account,
                    id: record.id.uuidString,
                    deleted: true,
                    payload: try SyncPayloadCoding.encodeToString(AccountPayload(record))
                ),
                at: now - day
            )
        }
        try context.save()

        let outcome = try await device.coordinator.sync()

        #expect(try device.context.fetch(FetchDescriptor<AccountRecord>()).map(\.displayName) == ["readded"])
        #expect(outcome.removedAccountIDs == [removed.id])
        #expect(await cloud.live(.account) == [readded.id.uuidString])
    }

    @Test("A first run that is cut short starts over and still uploads everything")
    func interruptedFirstRun() async throws {
        let cloud = FakeProvider("cloud")
        let device = try Device("mac", provider: cloud)
        try addFilter("local", to: device)
        for pattern in ["a", "b", "c"] {
            await cloud.put(try filterRecord(pattern, id: UUID(), updatedAt: .now), at: .now)
        }
        await cloud.failPull(with: .iCloud(.failed(code: 3)), afterPages: 1)

        await #expect(throws: SyncError.self) { try await device.coordinator.sync() }
        #expect(await cloud.pushed.isEmpty)

        try await device.coordinator.sync()
        #expect(try device.filters() == ["a", "b", "c", "local"])
        // Only the one the provider did not have.
        #expect(await cloud.pushed.count == 1)
    }

    @Test("A first run reads to the end, whatever the page limit")
    func firstRunIgnoresPageLimit() async throws {
        let cloud = FakeProvider("cloud")
        let device = try Device("mac", provider: cloud, maxPages: 2)
        for index in 0..<10 {
            await cloud.put(try filterRecord("\(index)", id: UUID(), updatedAt: .now), at: .now)
        }

        #expect(try await device.coordinator.sync().isComplete)
        #expect(try device.filters().count == 10)
        #expect(await cloud.pushed.isEmpty)
    }

    @Test("Going from one provider to the other and back leaves nothing behind")
    func thereAndBack() async throws {
        let server = FakeProvider(SyncClient.identity)
        let cloud = FakeProvider("cloud")
        let device = try Device("mac", provider: cloud)
        try addFilter("first", to: device)
        try await device.coordinator.sync()

        await device.coordinator.use(server)
        try await device.coordinator.sync()
        #expect(await server.live(.filter).count == 1)

        try addFilter("second", to: device)
        await device.coordinator.use(cloud)
        try await device.coordinator.sync()
        #expect(await cloud.live(.filter).count == 2)
    }

    @Test("An expired change token starts over within the same run")
    func expiredToken() async throws {
        let cloud = FakeProvider("cloud")
        let device = try Device("mac", provider: cloud)
        try await device.coordinator.sync()
        await cloud.put(try filterRecord("theirs", id: UUID(), updatedAt: .now), at: .now)
        await cloud.failPull(with: .cursorExpired)

        try await device.coordinator.sync()
        #expect(try device.filters() == ["theirs"])
    }

    @Test("A provider that always reports an expired token does not loop")
    func alwaysExpired() async throws {
        let cloud = FakeProvider("cloud")
        await cloud.failPull(with: .cursorExpired, repeatedly: true)
        let device = try Device("mac", provider: cloud)

        await #expect(throws: SyncError.cursorExpired) { try await device.coordinator.sync() }
    }

    @Test("A deletion made while the token was expiring is still sent")
    func deletionSurvivesStartingOver() async throws {
        let cloud = FakeProvider("cloud")
        let device = try Device("mac", provider: cloud)
        let id = UUID()
        await cloud.put(try filterRecord("x", id: id, updatedAt: .now - day), at: .now - day)
        try await device.coordinator.sync()

        let context = device.context
        try context.delete(model: FilterRule.self)
        try SyncOutbox.recordFilterDeletion(id: id, in: context)
        try context.save()
        await cloud.failPull(with: .cursorExpired)
        try await device.coordinator.sync()

        #expect(try device.filters().isEmpty)
        #expect(await cloud.live(.filter).isEmpty)
    }

    @Test("Changes wait for a full iCloud storage, however long it takes")
    func fullStorageKeepsChanges() async throws {
        let cloud = FakeProvider("cloud")
        let device = try Device("mac", provider: cloud)
        try addFilter("patient", to: device)
        await cloud.failPushes(with: .iCloud(.storageFull))

        for _ in 0..<8 {
            await #expect(throws: SyncError.iCloud(.storageFull)) { try await device.coordinator.sync() }
        }
        await cloud.failPushes(with: nil)
        try await device.coordinator.sync()

        #expect(await cloud.live(.filter).count == 1)
    }

    @Test("Deleting the data in the iCloud settings turns sync off, and turning it on uploads again")
    func dataDeleted() async throws {
        let defaults = UserDefaults(suiteName: "readread.tests.\(UUID().uuidString)")!
        let endpoint = SyncEndpoint(defaults: defaults, supportsICloud: true)
        endpoint.saveSettings(SyncEndpointSettings(provider: .iCloud))
        let first = FakeProvider("cloud")
        let container = try ReadReadStore.inMemoryContainer()
        let engine = RefreshEngine(
            container: container,
            endpoint: endpoint,
            makeCloudClient: { first },
            badge: BadgePublisher { _ in }
        )
        let context = ModelContext(container)
        context.insert(FilterRule(pattern: "kept"))
        try context.save()
        try await engine.perform(.syncState, trigger: .manual)
        #expect(await first.live(.filter).count == 1)

        await first.failPull(with: .iCloud(.dataDeleted))
        await #expect(throws: SyncError.iCloud(.dataDeleted)) {
            try await engine.perform(.syncState, trigger: .timer)
        }
        #expect(!endpoint.loadSettings().isEnabled)
        #expect(endpoint.loadSettings().provider == .iCloud)

        await first.forgetPushed()
        try await engine.perform(.syncState, trigger: .timer)
        #expect(await first.pushed.isEmpty)

        endpoint.saveSettings(SyncEndpointSettings(provider: .iCloud))
        let second = FakeProvider("cloud")
        let restarted = RefreshEngine(
            container: container,
            endpoint: endpoint,
            makeCloudClient: { second },
            badge: BadgePublisher { _ in }
        )
        try await restarted.perform(.syncState, trigger: .manual)
        #expect(await second.live(.filter).count == 1)
    }
}
