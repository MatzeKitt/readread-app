import Foundation
import SwiftData

/// Clearing one of the reader's own posts out of the local store, after its instance deleted it.
///
/// The instance stops listing the post, which does nothing about the rows already fetched: a
/// refresh only looks for newer posts, so they would stay until retention prunes them.
///
/// A Read Later entry stays. It is a snapshot the reader made on purpose, and it outlives its
/// source everywhere else too.
public enum PostDeletion {

    /// What stands for the post in the store.
    public struct Rows {

        /// Every copy, in every account's timeline, and every boost of it.
        public var items: [CachedItem]

        /// The likes and boosts of it, which the instance drops together with the post.
        public var notifications: [InteractionNotification]

        /// The ids a list can have selected, so a pane showing one of these can be cleared first.
        public var ids: Set<String> { Set(items.map(\.id) + notifications.map(\.id)) }
    }

    /// Finds the rows of a post.
    ///
    /// - Parameters:
    ///   - itemID: The row the reader acted on.
    ///   - duplicateKey: The post's address, which every copy and boost of it carries. See
    ///     ``CachedItem/duplicateKey``. A row without one is matched by `itemID` alone.
    ///   - authorAccountID: The reader's account that wrote it, which is the one notified about it.
    ///   - statusID: The post's id on that account's instance.
    public static func rows(
        itemID: String,
        duplicateKey: String?,
        authorAccountID: UUID,
        statusID: String,
        in context: ModelContext
    ) throws -> Rows {
        var items = try context.fetch(FetchDescriptor<CachedItem>(predicate: #Predicate { $0.id == itemID }))
        // An empty key stands for a payload that would not decode, not for a post.
        if let duplicateKey, !duplicateKey.isEmpty {
            items += try context.fetch(FetchDescriptor<CachedItem>(
                predicate: #Predicate { $0.duplicateKey == duplicateKey && $0.id != itemID }
            ))
        }
        let notifications = try context.fetch(FetchDescriptor<InteractionNotification>(
            predicate: #Predicate { $0.accountID == authorAccountID && $0.statusID == statusID }
        ))
        return Rows(items: items, notifications: notifications)
    }

    /// Removes the rows. Does not save.
    ///
    /// No ``DuplicateElection`` afterwards, unlike a mute: no copy is left to take over.
    public static func remove(_ rows: Rows, in context: ModelContext) {
        rows.items.forEach(context.delete)
        rows.notifications.forEach(context.delete)
    }
}
