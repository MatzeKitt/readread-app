import Foundation
import SwiftData
import Testing

@testable import ReadReadModel

/// Clearing a deleted post out of the local store: all of it, and nothing else.
@Suite("Post deletion")
struct PostDeletionTests {

    private let author = UUID()
    private let other = UUID()

    private func insert(_ id: String, accountID: UUID, duplicateKey: String?, in context: ModelContext) {
        let key = SortKey(millis: 1_700_000_000_000, id: id)
        let item = CachedItem(
            id: id,
            sourceID: "home",
            accountID: accountID,
            kind: .status,
            title: "Post \(id)",
            publishedAt: Date(millisecondsSinceEpoch: 1_700_000_000_000),
            sortKey: key,
            ingestKey: key
        )
        item.duplicateKey = duplicateKey
        context.insert(item)
    }

    private func insertNotification(_ id: String, accountID: UUID, statusID: String, in context: ModelContext) {
        context.insert(InteractionNotification(
            accountID: accountID,
            notificationID: id,
            kind: .favourite,
            createdAt: .now,
            actorID: "1",
            actorName: "Someone",
            actorHandle: "someone@example.social",
            statusID: statusID
        ))
    }

    private func remaining(in context: ModelContext) throws -> [String] {
        try context.fetch(FetchDescriptor<CachedItem>()).map(\.id).sorted()
    }

    @Test("Every copy and boost of the post goes, and no other post")
    func removesEveryCopy() throws {
        let context = ModelContext(try ReadReadStore.inMemoryContainer())
        insert("own", accountID: author, duplicateKey: "https://a.social/1", in: context)
        insert("boost", accountID: author, duplicateKey: "https://a.social/1", in: context)
        insert("copy", accountID: other, duplicateKey: "https://a.social/1", in: context)
        insert("unrelated", accountID: author, duplicateKey: "https://a.social/2", in: context)

        let rows = try PostDeletion.rows(
            itemID: "copy", duplicateKey: "https://a.social/1", authorAccountID: author, statusID: "1", in: context
        )
        #expect(rows.ids == ["own", "boost", "copy"])

        PostDeletion.remove(rows, in: context)
        try context.save()
        #expect(try remaining(in: context) == ["unrelated"])
    }

    /// Both stand for "unknown", so matching on them would take every other unknown row along.
    @Test("A row without a usable key goes alone", arguments: [nil, ""])
    func unknownKey(_ key: String?) throws {
        let context = ModelContext(try ReadReadStore.inMemoryContainer())
        insert("own", accountID: author, duplicateKey: key, in: context)
        insert("unrelated", accountID: author, duplicateKey: key, in: context)

        let rows = try PostDeletion.rows(
            itemID: "own", duplicateKey: key, authorAccountID: author, statusID: "1", in: context
        )
        PostDeletion.remove(rows, in: context)
        try context.save()
        #expect(try remaining(in: context) == ["unrelated"])
    }

    @Test("The post's likes and boosts go from Notifications, by the author's account only")
    func removesNotifications() throws {
        let context = ModelContext(try ReadReadStore.inMemoryContainer())
        insertNotification("1", accountID: author, statusID: "1", in: context)
        insertNotification("2", accountID: author, statusID: "2", in: context)
        insertNotification("3", accountID: other, statusID: "1", in: context)

        let rows = try PostDeletion.rows(
            itemID: "own", duplicateKey: nil, authorAccountID: author, statusID: "1", in: context
        )
        PostDeletion.remove(rows, in: context)
        try context.save()

        let left = try context.fetch(FetchDescriptor<InteractionNotification>()).map(\.notificationID).sorted()
        #expect(left == ["2", "3"])
    }
}
