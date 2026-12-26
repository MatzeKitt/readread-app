import SwiftUI

#if os(macOS)
import AppKit
#endif

extension View {

    /// A context menu that also opens over selectable text inside the view, on the Mac.
    ///
    /// A plain `contextMenu` does not: selectable text is a view of its own that answers a
    /// right-click with the menu of an editable text field. For a post, that is nearly all of it.
    /// Text that is selected keeps that menu, which is where Copy and Look Up are.
    ///
    /// The Mac only. A long press is how text is selected on iOS, and the pane's toolbar has the
    /// post's actions there.
    @ViewBuilder
    func paneContextMenu<MenuItems: View>(@ViewBuilder menuItems: () -> MenuItems) -> some View {
        #if os(macOS)
        contentShape(.rect)
            .contextMenu(menuItems: menuItems)
            .background { TextContextMenuRedirect() }
        #else
        self
        #endif
    }
}

#if os(macOS)
/// Watches for right-clicks on selectable text in front of it, and opens the surrounding menu.
///
/// An event monitor rather than a view laid over the text: that would have to let every other
/// click, drag and hover through to the links, the media and the selection underneath.
private struct TextContextMenuRedirect: NSViewRepresentable {

    func makeNSView(context: Context) -> TextContextMenuRedirectView { TextContextMenuRedirectView() }
    func updateNSView(_ view: TextContextMenuRedirectView, context: Context) {}
}

final class TextContextMenuRedirectView: NSView {

    private var monitor: Any?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stop()
        guard window != nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .leftMouseDown]) { [weak self] event in
            // A Control-click is the other way to ask for a menu.
            guard event.type == .rightMouseDown || event.modifierFlags.contains(.control),
                  let self, let (menu, view) = surroundingMenu(for: event)
            else { return event }
            NSMenu.popUpContextMenu(menu, with: event, for: view)
            return nil
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil { stop() }
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    /// The menu to open instead of the text's, or nil when the click is none of this view's
    /// business: outside it, not on text, or on text with something selected.
    func surroundingMenu(for event: NSEvent) -> (NSMenu, NSView)? {
        guard let window, event.window === window else { return nil }
        let point = convert(event.locationInWindow, from: nil)
        guard bounds.contains(point), visibleRect.contains(point),
              let hit = window.contentView?.superview?.hitTest(event.locationInWindow),
              // SwiftUI's selectable text is a private view, so it is told by what it does.
              hit.responds(to: #selector(NSResponder.selectAll(_:))),
              !Self.hasSelection(hit)
        else { return nil }

        // The way AppKit itself looks for a menu, only starting above the text.
        var candidate = hit.superview
        while let view = candidate {
            if let menu = view.menu(for: event) { return (menu, view) }
            candidate = view.superview
        }
        return nil
    }

    /// Whether `text` has anything selected: whether it has something to put on a pasteboard. Asked
    /// with one of its own, so what the reader has copied stays.
    private static func hasSelection(_ text: NSView) -> Bool {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        return (text as? any NSServicesMenuRequestor)?.writeSelection?(to: pasteboard, types: [.string]) ?? false
    }
}
#endif
