import Foundation
import SwiftData
import Testing

@testable import ReadReadModel

/// The count beside Notifications and in the badge: what has not been seen, for accounts that are
/// switched on.
@Suite("Interaction notification store")
struct InteractionNotificationTests {

    private let accountID = UUID(uuidString: "DDDDDDDD-0000-0000-0000-000000000053")!

    private func makeContext(enabled: Bool = true) throws -> ModelContext {
        let context = ModelContext(try ReadReadStore.inMemoryContainer())
        context.insert(AccountRecord(
            id: accountID,
            kind: .mastodon,
            displayName: "Mastodon",
            serverURLString: "https://mastodon.social",
            username: "matze",
            isEnabled: enabled
        ))
        return context
    }

    @discardableResult
    private func insert(
        _ id: String,
        unseen: Bool = true,
        at seconds: TimeInterval = 0,
        in context: ModelContext
    ) -> InteractionNotification {
        let row = InteractionNotification(
            accountID: accountID,
            notificationID: id,
            kind: .favourite,
            createdAt: Date(timeIntervalSince1970: 1_800_000_000 + seconds),
            actorID: "77",
            actorName: "Ada",
            actorHandle: "ada@other.example",
            statusID: "111",
            isUnseen: unseen
        )
        context.insert(row)
        return row
    }

    @Test("Only unseen notifications are counted, and the scope counts the same")
    func countsUnseen() throws {
        let context = try makeContext()
        insert("1", unseen: true, in: context)
        insert("2", unseen: true, in: context)
        insert("3", unseen: false, in: context)
        try context.save()

        #expect(try InteractionNotifications.unseenCount(in: context) == 2)
        #expect(try ThresholdService.newerCount(for: .notifications, in: context) == 2)
        #expect(try ThresholdService.lateArrivalCount(for: .notifications, in: context) == 0)
    }

    /// Every other list withholds a switched-off account's items, and a count pointing at rows the
    /// list does not show would point at nothing.
    @Test("A switched-off account's notifications are not counted")
    func disabledAccountIsLeftOut() throws {
        let context = try makeContext(enabled: false)
        insert("1", in: context)
        try context.save()

        #expect(try InteractionNotifications.unseenCount(in: context) == 0)
    }

    @Test("Marking seen clears the count and reports what was new")
    func markSeen() throws {
        let context = try makeContext()
        let new = insert("1", unseen: true, in: context)
        insert("2", unseen: false, in: context)
        try context.save()

        let wasNew = try InteractionNotifications.markSeen(in: context)
        try context.save()

        #expect(wasNew == [new.id])
        #expect(try InteractionNotifications.unseenCount(in: context) == 0)
    }

    @Test("Pruning keeps the newest")
    func pruneKeepsNewest() throws {
        let context = try makeContext()
        for index in 0..<5 {
            insert(String(index), at: TimeInterval(index), in: context)
        }
        try context.save()

        let removed = try InteractionNotifications.prune(accountID: accountID, keeping: 2, in: context)
        try context.save()

        #expect(removed == 3)
        let kept = try context.fetch(FetchDescriptor<InteractionNotification>()).map(\.notificationID).sorted()
        #expect(kept == ["3", "4"])
    }
}
