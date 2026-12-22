import Foundation
import ReadReadModel
import Testing

@testable import ReadReadUI

/// The Filtered Items row, which moved out of the filter settings and into the sidebar.
@Suite("Filtered Items in the sidebar")
struct SidebarFilteredRowTests {

    private var smartRows: [SidebarRow] {
        SidebarTree.build(accounts: [], sources: []).first?.rows ?? []
    }

    /// Present with no accounts, no feeds and no rules — the same bargain the other smart lists
    /// make. A row that appeared only once something was hidden would be missing exactly when
    /// someone went looking for what had gone.
    @Test("It is always in the sidebar")
    func alwaysPresent() {
        #expect(smartRows.contains { $0.kind == .filtered })
    }

    @Test("It sits with the other smart lists and addresses the filtered scope")
    func addressesTheFilteredScope() throws {
        let row = try #require(smartRows.first { $0.kind == .filtered })

        #expect(row.scope == .filtered)
        #expect(row.children.isEmpty)
    }

    /// The row is identified by its scope, so a collision would make two sidebar rows share an id.
    @Test("Its id is distinct from the other smart lists")
    func hasADistinctID() {
        let ids = smartRows.map(\.id)

        #expect(Set(ids).count == ids.count)
    }
}

/// The order ⌘1 to ⌘5 follow. `ScopeCommands` numbers ``SidebarTree/smartLists`` as it finds them,
/// so these tests pin down which list each key opens.
@Suite("Go menu shortcuts")
struct ScopeShortcutOrderTests {

    /// The issue's own order (REA-42): All Items, Read Later, Older Items, Filtered Items. Any
    /// change to it moves a key someone has learned.
    @Test("⌘1 to ⌘4 open the smart lists in their fixed order")
    func fixedOrder() {
        #expect(SidebarTree.smartLists.map(\.scope) == [.all, .readLater, .lateArrivals, .filtered])
    }

    /// The menu and the sidebar read the same list, so the key for a row is its position on screen.
    @Test("The sidebar shows the same lists in the same order")
    func matchesTheSidebar() {
        let sidebar = SidebarTree.build(accounts: [], sources: []).first?.rows ?? []

        #expect(sidebar.map(\.scope) == SidebarTree.smartLists.map(\.scope))
    }

    /// After the smart lists, so the keys they have always had stay theirs.
    @Test("⌘5 opens Notifications")
    func notificationsComeLast() {
        #expect(SidebarTree.goMenuLists.map(\.scope) == [.all, .readLater, .lateArrivals, .filtered, .notifications])
    }

    /// Only shown with a Mastodon account to be notified about, and then below the smart lists,
    /// in the place its key says.
    @Test("Notifications follows the smart lists once there is a Mastodon account")
    func notificationsRowNeedsMastodon() {
        let mastodon = AccountRecord(
            kind: .mastodon,
            displayName: "Mastodon",
            serverURLString: "https://mastodon.social",
            username: "matze"
        )
        let freshRSS = AccountRecord(
            kind: .freshRSS,
            displayName: "FreshRSS",
            serverURLString: "https://rss.example.net",
            username: "matze"
        )

        let withMastodon = SidebarTree.build(accounts: [mastodon], sources: []).first?.rows ?? []
        let withoutMastodon = SidebarTree.build(accounts: [freshRSS], sources: []).first?.rows ?? []

        #expect(withMastodon.map(\.scope) == SidebarTree.goMenuLists.map(\.scope))
        #expect(withoutMastodon.map(\.scope) == SidebarTree.smartLists.map(\.scope))
    }

    /// The digit the sidebar's key caps show, which has to be the one the menu binds.
    @Test("Each smart list has its digit, and nothing else has one")
    func digits() {
        #expect(SidebarTree.shortcutDigit(for: .all) == 1)
        #expect(SidebarTree.shortcutDigit(for: .readLater) == 2)
        #expect(SidebarTree.shortcutDigit(for: .lateArrivals) == 3)
        #expect(SidebarTree.shortcutDigit(for: .filtered) == 4)
        #expect(SidebarTree.shortcutDigit(for: .notifications) == 5)
        #expect(SidebarTree.shortcutDigit(for: .folder("News")) == nil)
        #expect(SidebarTree.shortcutDigit(for: .source("feed/1")) == nil)
    }
}

/// When the sidebar's key caps appear and go.
@Suite("Key caps while ⌘ is held")
@MainActor
struct CommandKeyHintsTests {

    @Test("Pressing ⌘ shows them at once")
    func showsImmediately() {
        let hints = CommandKeyHints()

        hints.modifiersChanged(commandAlone: true)
        #expect(hints.isShowing)
    }

    @Test("Adding another modifier, or leaving the window, hides them at once")
    func hidesImmediately() {
        let hints = CommandKeyHints()

        hints.modifiersChanged(commandAlone: true)
        hints.modifiersChanged(commandAlone: false)
        #expect(!hints.isShowing)

        hints.modifiersChanged(commandAlone: true)
        hints.reset()
        #expect(!hints.isShowing)
    }
}
