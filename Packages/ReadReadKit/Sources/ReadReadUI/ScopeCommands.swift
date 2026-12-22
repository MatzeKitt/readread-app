import ReadReadModel
import SwiftUI

extension FocusedValues {

    /// The sidebar selection of the window in front, which is what ``ScopeCommands`` changes.
    ///
    /// Published by `RootView` as a *scene* value, so it can be read wherever focus sits in that
    /// window. That includes the timeline, the reading pane or nothing at all. A plain focused value
    /// would only be there while focus was inside the view that published it.
    @Entry var selectedScope: Binding<ScopeID?>?

    /// Whether the window in front has a Mastodon account switched on, and so shows
    /// Notifications in its sidebar. Published by `RootView` beside ``selectedScope``.
    @Entry var hasMastodonAccount: Bool?
}

/// The Go menu: ⌘1 to ⌘4 open the smart lists at the top of the sidebar, and ⌘5 Notifications.
///
/// Menu commands rather than hidden buttons with a `keyboardShortcut` in the window. A menu item
/// fires wherever focus sits, while a shortcut on a view in the window can lose to whichever
/// list has focus. A menu item also lets people find the keys. On the Mac they sit in the menu bar,
/// and on iPad they are in the list that holding ⌘ brings up.
///
/// The rows come from ``SidebarTree/goMenuLists``, so the titles, symbols and order are the
/// sidebar's own.
public struct ScopeCommands: Commands {

    @FocusedValue(\.selectedScope) private var selectedScope
    @FocusedValue(\.hasMastodonAccount) private var hasMastodonAccount

    public init() {}

    public var body: some Commands {
        CommandMenu("Go") {
            ForEach(SidebarTree.goMenuLists) { row in
                // Never `nil` for a smart list, but the digit comes from the same lookup the
                // sidebar's key caps use, so the menu and the key caps cannot disagree.
                if let digit = SidebarTree.shortcutDigit(for: row.scope) {
                    Button(row.title, systemImage: row.systemImage) {
                        selectedScope?.wrappedValue = row.scope
                    }
                    .keyboardShortcut(KeyEquivalent(Character(String(digit))), modifiers: .command)
                    // Disabled when no main window is in front, such as when the settings window
                    // has focus, rather than switching a window the reader is not looking at.
                    .disabled(selectedScope == nil || !isAvailable(row))
                }
            }
        }
    }

    /// Whether the window in front shows this row in its sidebar.
    ///
    /// Only Notifications can be missing, when there is no Mastodon account. Opening a list the
    /// sidebar does not show would leave nothing selected there and an empty list beside it.
    private func isAvailable(_ row: SidebarRow) -> Bool {
        guard case .notifications = row.kind else { return true }
        return hasMastodonAccount == true
    }
}
