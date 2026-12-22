import Foundation
import ReadReadModel

/// Which service carries this device's synced records.
public enum SyncProvider: String, Sendable, Codable, CaseIterable {

    /// The self-hosted sync service, see ``SyncClient``.
    case server

    /// The reader's private iCloud database, see ``CloudSyncClient``.
    case iCloud
}

/// Where a pull continues from.
///
/// Both providers number their changes, but only the server does it with a number: CloudKit hands
/// out an opaque token. Each provider reads its own half and leaves the other alone.
public struct SyncPullCursor: Sendable, Equatable {

    /// The highest revision pulled from the server.
    public var revision: Int

    /// CloudKit's archived change token, `nil` before the first pull.
    public var changeToken: Data?

    public init(revision: Int = 0, changeToken: Data? = nil) {
        self.revision = revision
        self.changeToken = changeToken
    }
}

/// A service that stores sync records without looking inside them.
///
/// The seam between ``SyncCoordinator`` and whichever provider the reader chose. It is this narrow
/// because the merge policy lives in ``SyncStore``: a provider only hands over what changed and
/// takes what is new, so a second provider needs no second set of rules.
public protocol SyncTransport: Sendable {

    /// Names the data set behind this provider.
    ///
    /// The store remembers which one it last settled with. When the answer changes, because the
    /// reader switched providers or signed in to another iCloud account, the next run starts from
    /// the beginning and uploads what this device has. See ``SyncStore/prepare(for:)``.
    func identity() async throws -> String

    /// Fetches one page of changes after `cursor`.
    func pull(after cursor: SyncPullCursor) async throws -> SyncChangesPage

    /// Stores a batch of records, replacing the ones that exist.
    func store(_ records: [SyncPushRecord]) async throws

    /// How far this device's clock is ahead of the provider's, if the provider says. See
    /// ``ClockSkew``.
    var lastClockSkew: TimeInterval? { get async }
}

extension SyncClient: SyncTransport {

    /// One fixed name rather than the server's address: correcting a typo in the address is not a
    /// change of provider.
    public static let identity = "server"

    public func identity() -> String { Self.identity }

    public func pull(after cursor: SyncPullCursor) async throws -> SyncChangesPage {
        try await pull(since: cursor.revision)
    }

    public func store(_ records: [SyncPushRecord]) async throws {
        _ = try await push(records)
    }
}
