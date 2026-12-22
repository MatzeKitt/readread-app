import Foundation
import SwiftData

/// Creates the app's SwiftData container.
///
/// There is exactly one store and it is entirely local. Sync goes through an outbox to the
/// self-hosted server or to iCloud, never through SwiftData's CloudKit mirroring, which is why the
/// models here are free to use `#Unique` constraints and non-optional attributes — restrictions
/// mirroring would otherwise impose on the whole schema.
///
/// Every configuration therefore says `cloudKitDatabase: .none`. The default, `.automatic`, turns
/// mirroring on as soon as the app has an iCloud entitlement, and with this schema the store then
/// fails to open.
public enum ReadReadStore {

    /// Every model in the store. Cache models and synced models live together because they are
    /// queried together (a timeline row needs its item, its source and its position), and a single
    /// store keeps those reads in one transaction.
    public static let schema = Schema([
        CachedItem.self,
        CachedSource.self,
        SyncCursor.self,
        PositionMark.self,
        ReadLaterEntry.self,
        FilterRule.self,
        ReplySubscription.self,
        AccountRecord.self,
        PendingChange.self,
        SyncState.self,
        InteractionNotification.self,
    ])

    /// The on-disk container used by the app.
    public static func container(url: URL? = nil) throws -> ModelContainer {
        let configuration = if let url {
            ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none)
        } else {
            ModelConfiguration(schema: schema, cloudKitDatabase: .none)
        }
        return try ModelContainer(for: schema, configurations: [configuration])
    }

    /// An ephemeral container for tests and previews.
    public static func inMemoryContainer() throws -> ModelContainer {
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        return try ModelContainer(for: schema, configurations: [configuration])
    }
}
