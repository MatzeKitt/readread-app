import Observation
import SwiftUI

/// Whether the sidebar shows the ⌘1 to ⌘4 key caps beside the smart lists. They show while ⌘ is
/// held on its own.
///
/// An object rather than `@State` on `SidebarView`, so that the sidebar's own body never reads
/// the flag. Rebuilding the sidebar's `List` takes first responder from the window (see
/// `SidebarView.rows`), and holding ⌘ is often the start of a shortcut aimed at the timeline.
/// Only the rows read ``isShowing``, so a change redraws the rows and nothing else.
@MainActor
@Observable
final class CommandKeyHints {

    private(set) var isShowing = false

    /// Called whenever the held modifiers change. `commandAlone` is true when ⌘ is the only one
    /// down. With ⇧ or ⌥ as well, ⌘1 would no longer be the key being pressed.
    ///
    /// No delay before the key caps appear: they show the moment ⌘ goes down. The cost is a brief
    /// flash during a quick ⌘R or ⌘F.
    func modifiersChanged(commandAlone: Bool) {
        set(commandAlone)
    }

    /// Hides the key caps.
    ///
    /// Used when the window stops being the active one. ⌘-Tab is the common way to leave, and the
    /// release of ⌘ then goes to the other app. Without this the key caps would still be showing
    /// on return.
    func reset() {
        set(false)
    }

    /// Only writes when the value changes. An `@Observable` setter invalidates its readers even
    /// when the value is the same, and every press or release of ⇧ or ⌥ would redraw the rows.
    private func set(_ showing: Bool) {
        if isShowing != showing { isShowing = showing }
    }
}

#if os(macOS)
/// Feeds ``CommandKeyHints`` from the keyboard.
///
/// A modifier rather than code in `SidebarView.body`, because it reads the window's active state.
/// When that value changes, only this modifier's body runs again. The sidebar's `List`, which
/// comes in as `content`, is not rebuilt.
private struct CommandKeyTracking: ViewModifier {

    let hints: CommandKeyHints

    @Environment(\.controlActiveState) private var activeState

    func body(content: Content) -> some View {
        content
            // Caps Lock and the function key are masked out, so they do not stop the key caps
            // from showing.
            .onModifierKeysChanged(mask: [.command, .shift, .option, .control], initial: false) { _, held in
                hints.modifiersChanged(commandAlone: held == .command)
            }
            .onChange(of: activeState) { hints.reset() }
    }
}
#endif

extension View {

    /// Shows the sidebar's key caps while ⌘ is held. See ``CommandKeyHints``.
    ///
    /// Mac only. `onModifierKeysChanged` is unavailable on iOS, and iPad does not need it: holding
    /// ⌘ there brings up the system's own list of shortcuts, which shows the Go menu's keys. Key
    /// caps in the sidebar would appear behind it, showing the same keys a second time.
    @ViewBuilder
    func tracksCommandKey(_ hints: CommandKeyHints) -> some View {
        #if os(macOS)
        modifier(CommandKeyTracking(hints: hints))
        #else
        self
        #endif
    }
}

/// A key drawn as a key cap, such as `1`: a small raised key beside a sidebar title.
///
/// The digit alone, without ⌘. The caps only show while ⌘ is held, so the ⌘ is already under the
/// reader's finger.
struct KeyCap: View {

    let text: String

    var body: some View {
        Text(verbatim: text)
            .font(.caption.weight(.medium))
            // So `1` and `4` are the same width, and the key caps line up down the sidebar.
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    // The `fill` hierarchy for the same reason as the count badge: it is meant for
                    // backgrounds, and it inverts with the colour scheme where content colours
                    // do not.
                    .fill(.fill.tertiary)
                    // The darker lower edge is what makes it read as a key rather than another
                    // count pill.
                    .shadow(color: .primary.opacity(0.25), radius: 0, x: 0, y: 1)
            }
            .overlay {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(.separator, lineWidth: 0.5)
            }
    }
}
