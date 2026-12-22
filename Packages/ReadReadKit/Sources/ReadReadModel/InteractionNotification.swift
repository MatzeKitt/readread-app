import Foundation
import SwiftData

/// Someone liked or boosted one of the reader's own posts.
///
/// Its own model rather than a `CachedItem`, because it is not a post: it is *an act on* a post,
/// by someone else, and the post is usually one the reader wrote weeks ago. Written into the item
/// cache it would land in the home timeline at the post's own date, far below the reading
/// position, and count as nothing; written at the notification's date it would put an old post at
/// the top of the timeline. Neither is what a notification is.
///
/// Device-local and never synced. Whether a notification has been seen is a flag on the row rather
/// than a reading position, because this list is not read through the way a timeline is — opening
/// it is looking at it. See ``InteractionNotifications/markSeen(in:)``.
@Model
public final class InteractionNotification {

    /// `<accountUUID>:<notification id>`. Namespaced by account because two accounts on the same
    /// instance see the same notification ids for different events.
    #Unique<InteractionNotification>([\.id])

    // The sidebar asks for the unseen count on every save, so it must be answerable from an index.
    #Index<InteractionNotification>([\.isUnseen], [\.sortKeyRaw], [\.accountID, \.sortKeyRaw])

    public var id: String = ""

    public var accountID: UUID = UUID()

    /// The instance's own notification id. Opaque, ordered length-then-lexically like a status id.
    public var notificationID: String = ""

    /// ``InteractionNotification/Kind`` raw value. Raw so it is predicate-usable.
    public var kindRaw: String = Kind.favourite.rawValue

    /// When the like or boost happened — not when the post was written.
    public var createdAt: Date = Date.distantPast

    /// ``SortKey`` of ``createdAt`` and ``id``, so the list orders the same way on every device and
    /// two notifications in one millisecond still have a stable order.
    public var sortKeyRaw: String = ""

    /// The account that acted, by its id **on this account's instance**.
    public var actorID: String = ""
    public var actorName: String = ""

    /// `user@host`, without the leading `@`.
    public var actorHandle: String = ""
    public var actorAvatarURLString: String?

    /// The post that was liked or boosted, by its id on this account's instance.
    public var statusID: String = ""
    public var statusURLString: String?

    /// The post's text, plain, for the row. Its content warning instead, when it has one, so the
    /// list does not show what the warning is there to hold back.
    public var statusText: String = ""

    /// The post as the instance sent it, JSON-encoded, so the reading pane can show it in full when
    /// the cache does not hold it — which for an older post is the usual case.
    public var statusPayload: Data?

    /// Whether the reader has yet to see this. What the sidebar and the badge count.
    public var isUnseen: Bool = true

    public enum Kind: String, Sendable, CaseIterable {
        case favourite
        case reblog
    }

    public var kind: Kind {
        Kind(rawValue: kindRaw) ?? .favourite
    }

    /// The cache's id for the post acted on, if the cache holds it.
    public var statusItemID: String {
        SourceIdentifier.mastodonItem(accountID: accountID, statusID: statusID)
    }

    public var statusURL: URL? {
        statusURLString.flatMap(URL.init(string:))
    }

    public init(
        accountID: UUID,
        notificationID: String,
        kind: Kind,
        createdAt: Date,
        actorID: String,
        actorName: String,
        actorHandle: String,
        actorAvatarURLString: String? = nil,
        statusID: String,
        statusURLString: String? = nil,
        statusText: String = "",
        statusPayload: Data? = nil,
        isUnseen: Bool = true
    ) {
        let id = Self.id(accountID: accountID, notificationID: notificationID)
        self.id = id
        self.accountID = accountID
        self.notificationID = notificationID
        kindRaw = kind.rawValue
        self.createdAt = createdAt
        sortKeyRaw = SortKey(date: createdAt, id: id).rawValue
        self.actorID = actorID
        self.actorName = actorName
        self.actorHandle = actorHandle
        self.actorAvatarURLString = actorAvatarURLString
        self.statusID = statusID
        self.statusURLString = statusURLString
        self.statusText = statusText
        self.statusPayload = statusPayload
        self.isUnseen = isUnseen
    }

    public static func id(accountID: UUID, notificationID: String) -> String {
        "\(accountID.uuidString):\(notificationID)"
    }
}

/// Reads and tidies ``InteractionNotification`` rows.
///
/// A namespace over a `ModelContext`, like ``ThresholdService``, so the same code runs on the main
/// context for the sidebar and on a background one during a refresh.
public enum InteractionNotifications {

    /// How many notifications to keep per account.
    ///
    /// A list of who liked what is looked at for its newest few screens, never scrolled back
    /// through for months. Bounded so a popular account does not grow the store without end.
    public static let keptPerAccount = 300

    /// Notifications the reader has not seen yet, across every enabled account.
    ///
    /// Switched-off accounts are left out like they are everywhere else: their items are withheld
    /// from every list, and a count that still included them would point at nothing.
    public static func unseenCount(in context: ModelContext) throws -> Int {
        let enabled = try enabledAccountIDs(in: context)
        guard !enabled.isEmpty else { return 0 }
        return try context.fetchCount(FetchDescriptor<InteractionNotification>(
            predicate: #Predicate { $0.isUnseen && enabled.contains($0.accountID) }
        ))
    }

    /// Marks every notification as seen.
    ///
    /// - Returns: The ids that were unseen until now, so the list can still tell them apart for as
    ///   long as it stays open.
    @discardableResult
    public static func markSeen(in context: ModelContext) throws -> Set<String> {
        let unseen = try context.fetch(FetchDescriptor<InteractionNotification>(
            predicate: #Predicate { $0.isUnseen }
        ))
        for notification in unseen {
            notification.isUnseen = false
        }
        return Set(unseen.map(\.id))
    }

    /// The accounts whose notifications are shown.
    public static func enabledAccountIDs(in context: ModelContext) throws -> [UUID] {
        try context.fetch(FetchDescriptor<AccountRecord>())
            .filter(\.isEnabled)
            .map(\.id)
    }

    /// Drops all but the newest ``keptPerAccount`` notifications of one account.
    ///
    /// - Returns: How many were removed.
    @discardableResult
    public static func prune(
        accountID: UUID,
        keeping limit: Int = keptPerAccount,
        in context: ModelContext
    ) throws -> Int {
        var descriptor = FetchDescriptor<InteractionNotification>(
            predicate: #Predicate { $0.accountID == accountID },
            sortBy: [SortDescriptor(\.sortKeyRaw, order: .reverse)]
        )
        descriptor.fetchOffset = limit
        let surplus = try context.fetch(descriptor)
        for notification in surplus {
            context.delete(notification)
        }
        return surplus.count
    }

    /// Removes an account's notifications, when the account itself goes.
    public static func deleteAll(accountID: UUID, in context: ModelContext) throws {
        try context.delete(
            model: InteractionNotification.self,
            where: #Predicate { $0.accountID == accountID }
        )
    }
}
