import Foundation
import ReadReadModel
import SwiftData

/// Moving this device's data to a provider it has not synced with before.
///
/// The outbox alone cannot do that. It holds what has not been sent *yet*, and after months of
/// syncing with one provider that is nothing, so a second provider would only ever receive the
/// changes made from then on.
///
/// The first run with a new provider therefore pulls everything it has, merges it, and queues
/// whatever this device has that the provider lacks. It happens **after** the pull, because another
/// device may have moved first, and what it uploaded can be newer than what is here.
extension SyncStore {

    /// What a provider holds for one record, collected during the first run.
    struct RemoteRecord: Sendable {
        var payload: String
        var deleted: Bool
        var updatedAt: Int

        init(_ record: SyncRecord) {
            payload = record.payload
            deleted = record.deleted
            updatedAt = record.updatedAt
        }
    }

    /// Stands for "none", as opposed to `nil`, which is a store from before there was a choice.
    private static let noProvider = ""

    /// Readies the store for a run with a provider.
    ///
    /// - Returns: Whether this is the first run with it, to be ended by ``adopt(_:remote:deviceID:)``.
    ///   Until then every run starts from the beginning, so one that is cut short loses nothing.
    func prepare(for identity: String) throws -> Bool {
        let state = try state()
        // A store without a provider has only ever known the server.
        guard (state.providerID ?? SyncClient.identity) != identity else { return false }

        state.providerID = Self.noProvider
        state.pullCursor = 0
        state.changeToken = nil
        state.lastPulledAt = nil
        state.clockSkewSeconds = nil
        state.clockSkewCheckedAt = nil
        try modelContext.save()
        return true
    }

    /// Makes the next run a first run, for a provider that has lost its data or this device's
    /// place in it.
    func forgetProvider() throws {
        try state().providerID = Self.noProvider
        try modelContext.save()
    }

    /// Queues everything the provider lacks and records that this device now syncs with it.
    ///
    /// - Parameters:
    ///   - remote: Everything the provider holds, by `PendingChange.key`.
    ///   - deviceID: Whose reading positions to upload. Only this device's: the other devices
    ///     upload their own, and a copy from here could replace a newer one.
    func adopt(_ identity: String, remote: [String: RemoteRecord], deviceID: String) throws {
        // What was queued for the old provider is rebuilt below from the merged records. Only a
        // deletion cannot be, so it stays if the provider still holds an older live record.
        for change in try modelContext.fetch(FetchDescriptor<PendingChange>()) {
            if let record = remote[change.key], !record.deleted, change.isNewerDeletion(than: record.updatedAt) {
                continue
            }
            modelContext.delete(change)
        }
        // Saved before the same unique keys are inserted again.
        try modelContext.save()

        func isMissing<Payload: Codable & SendableMetatype>(
            _ collection: SyncCollection, _ id: String, _ payload: Payload
        ) throws -> Bool {
            guard
                let record = remote[PendingChange.key(collection: collection, recordID: id)],
                !record.deleted
            else { return true }

            let local = try SyncPayloadCoding.encodeToString(payload)
            if record.payload == local { return false }
            // What was just pulled does not encode to the same text again: a date can lose a
            // millisecond on the way through. The provider's copy has to make the same trip to
            // tell a real difference from that, or every device would upload everything it got.
            let pulled = try? SyncPayloadCoding.decode(Payload.self, from: record.payload)
            return try pulled.map(SyncPayloadCoding.encodeToString) != local
        }

        let marks = FetchDescriptor<PositionMark>(predicate: #Predicate { $0.deviceID == deviceID })
        for mark in try modelContext.fetch(marks)
        where try isMissing(.position, mark.key, PositionPayload(mark)) {
            try SyncOutbox.record(mark, in: modelContext)
        }
        for entry in try modelContext.fetch(FetchDescriptor<ReadLaterEntry>())
        where try isMissing(.readLater, entry.itemID, ReadLaterPayload(entry)) {
            try SyncOutbox.record(entry, in: modelContext)
        }
        for rule in try modelContext.fetch(FetchDescriptor<FilterRule>())
        where try isMissing(.filter, rule.id.uuidString, FilterPayload(rule)) {
            try SyncOutbox.record(rule, in: modelContext)
        }
        for account in try modelContext.fetch(FetchDescriptor<AccountRecord>())
        where try isMissing(.account, account.id.uuidString, AccountPayload(account)) {
            try SyncOutbox.record(account, in: modelContext)
        }
        for subscription in try modelContext.fetch(FetchDescriptor<ReplySubscription>())
        where try isMissing(.replySubscription, subscription.id.uuidString, ReplySubscriptionPayload(subscription)) {
            try SyncOutbox.record(subscription, in: modelContext)
        }

        try state().providerID = identity
        try modelContext.save()
    }

    /// Whether what this device has was saved after the provider's tombstone for it.
    ///
    /// Only a question on a first run. In normal syncing a newer local change is still queued and
    /// keeps the record from being applied. A provider that is returned to, though, may remember a
    /// deletion from before the same thing was added again under the other one, and removing an
    /// account takes its password with it.
    func isNewerHere(than tombstone: SyncRecord) throws -> Bool {
        let id = tombstone.id
        let uuid = UUID(uuidString: id)
        let changedAt: Date?

        switch tombstone.collection {
        case .position:
            changedAt = nil
        case .readLater:
            changedAt = try modelContext.fetch(
                FetchDescriptor<ReadLaterEntry>(predicate: #Predicate { $0.itemID == id })
            ).first?.addedAt
        case .filter:
            changedAt = try modelContext.fetch(FetchDescriptor<FilterRule>())
                .first { $0.id == uuid }?.updatedAt
        case .replySubscription:
            changedAt = try modelContext.fetch(FetchDescriptor<ReplySubscription>())
                .first { $0.id == uuid }?.updatedAt
        case .account:
            // By identity as well as by id, because that is how the tombstone is matched.
            let payload = try? SyncPayloadCoding.decode(AccountPayload.self, from: tombstone.payload)
            let identity = payload.map {
                AccountIdentity(kindRaw: $0.kind, serverURLString: $0.serverURLString, username: $0.username)
            }
            changedAt = try modelContext.fetch(FetchDescriptor<AccountRecord>())
                .filter { $0.id == uuid || AccountIdentity($0) == identity }
                .map(\.createdAt).max()
        }

        guard let changedAt else { return false }
        return changedAt > Date(timeIntervalSince1970: Double(tombstone.updatedAt) / 1000)
    }
}

extension PendingChange {

    /// Whether this is a deletion made after the provider last stored the record.
    func isNewerDeletion(than updatedAt: Int) -> Bool {
        isDeletion && queuedAt > Date(timeIntervalSince1970: Double(updatedAt) / 1000)
    }
}
