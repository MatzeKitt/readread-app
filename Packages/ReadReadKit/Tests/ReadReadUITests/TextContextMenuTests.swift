#if os(macOS)
import AppKit
import SwiftUI
import Testing

@testable import ReadReadUI

/// Right-clicking a post's text opens the post's menu, although the text has one of its own.
@Suite("Context menu over text")
@MainActor
struct TextContextMenuTests {

    private struct Pane: View {
        var body: some View {
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: "Header").frame(maxWidth: .infinity, alignment: .leading).frame(height: 100)
                Text(verbatim: String(repeating: "Some long post text. ", count: 60))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: 200, alignment: .top)
                    .clipped()
            }
            .paneContextMenu { Button("Post Action") {} }
            .frame(width: 400, height: 400, alignment: .top)
        }
    }

    private func window() async throws -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: -5000, y: -5000, width: 400, height: 400),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Pane())
        window.orderBack(nil)
        try await Task.sleep(for: .milliseconds(200))
        window.contentView?.layoutSubtreeIfNeeded()
        return window
    }

    private func rightClick(_ point: NSPoint, in window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(
            with: .rightMouseDown, location: point, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
    }

    private func redirect(in view: NSView?) -> TextContextMenuRedirectView? {
        guard let view else { return nil }
        if let found = view as? TextContextMenuRedirectView { return found }
        return view.subviews.lazy.compactMap { redirect(in: $0) }.first
    }

    private let onText = NSPoint(x: 60, y: 280)
    private let onHeader = NSPoint(x: 60, y: 350)
    private let below = NSPoint(x: 60, y: 40)

    @Test("Over text, the post's menu opens")
    func overText() async throws {
        let window = try await window()
        defer { window.close() }
        let view = try #require(redirect(in: window.contentView))

        let (menu, _) = try #require(view.surroundingMenu(for: rightClick(onText, in: window)))
        menu.delegate?.menuNeedsUpdate?(menu)
        #expect(menu.items.map(\.title) == ["Post Action"])
    }

    /// There the menu opens without help, and answering as well would open it twice.
    @Test("Beside the text and outside the post, the click is left alone")
    func elsewhere() async throws {
        let window = try await window()
        defer { window.close() }
        let view = try #require(redirect(in: window.contentView))

        #expect(try view.surroundingMenu(for: rightClick(onHeader, in: window)) == nil)
        #expect(try view.surroundingMenu(for: rightClick(below, in: window)) == nil)
    }

    @Test("Selected text keeps its own menu")
    func selectedText() async throws {
        let window = try await window()
        defer { window.close() }
        let view = try #require(redirect(in: window.contentView))

        // Before selecting, so that nil below can only come from the selection.
        #expect(try view.surroundingMenu(for: rightClick(onText, in: window)) != nil)

        let text = try #require(window.contentView?.superview?.hitTest(onText))
        window.makeFirstResponder(text)
        text.perform(#selector(NSResponder.selectAll(_:)), with: nil)
        try await Task.sleep(for: .milliseconds(100))

        #expect(try view.surroundingMenu(for: rightClick(onText, in: window)) == nil)
    }
}
#endif
