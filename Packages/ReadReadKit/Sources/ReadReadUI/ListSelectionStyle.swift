import SwiftUI

#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// How a selected row is marked in the item lists.
///
/// ## Why the platform's own selection is not used
///
/// A `List(selection:)` fills the selected row with the accent colour, which is right for a picker
/// and too loud for this: the row carries a headline, a byline and three lines of excerpt, and
/// filling the whole thing in saturated blue turns the text into knockout white and shouts the
/// selection at a reader who is looking at the *content*. In a three-column reader the selection is
/// a marker of where you are, not the thing you came to look at.
///
/// So the fill becomes the quieter grey the platform already uses for a selection in a list that
/// does not have focus, and the accent colour is spent on an outline instead — present, unmistakable
/// at a glance, and it leaves the text set in the colours it was designed in.
struct SelectionMarker: View {

    let isSelected: Bool

    /// Matching the inset a `List` gives its rows, so the outline sits around the row rather than
    /// against the edges of the column.
    private static let cornerRadius: CGFloat = 8

    private static let borderWidth: CGFloat = 1.5

    /// The fill, shared with the focused post in the reading pane. See ``SurfaceFill``.
    ///
    /// It was the platform's *unemphasised* selection colour — `unemphasizedSelectedContentBackgroundColor`
    /// on the Mac, `.tertiarySystemFill` on iOS — chosen because a platform colour is already
    /// correct in both appearances and at every accessibility contrast setting. A hierarchical
    /// style is too, and it is the quieter of the two: the platform's is sized for a list where the
    /// selection *is* the content, and here the content is what you came to read.
    private static var fill: AnyShapeStyle { SurfaceFill.current }

    var body: some View {
        // Drawn even when unselected, as a clear rectangle, rather than switching to `EmptyView`.
        // `listRowBackground` takes whatever it is handed as the row's whole background, and
        // handing it two different view types would rebuild the row's background on every
        // selection change instead of animating one shape's colours.
        RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
            .fill(isSelected ? Self.fill : SurfaceFill.clear)
            .overlay {
                RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
                    .strokeBorder(isSelected ? Color.accentColor : Color.clear, lineWidth: Self.borderWidth)
            }
            // Inset vertically so consecutive selected-then-unselected rows do not share an edge,
            // and horizontally by nothing: the row's own insets already hold it off the column.
            .padding(.vertical, 1)
    }
}

extension View {

    /// A context menu for an item row, lifted on a surface of its own.
    ///
    /// On iOS a long press lifts the view the menu is attached to and shows it above the dimmed
    /// list. The row has no background of its own — its fill is ``SelectionMarker``, drawn behind
    /// it by the cell or as the list row's background, and that stays behind — so the lifted
    /// preview was bare text, laid over the menu and over the text of the rows around it.
    ///
    /// The backing is the plain background, not the selection fill, even under a selected row. The
    /// marker's fill, drawn as a cell background, comes out next to white; the same style drawn in
    /// the row comes out a visibly darker grey, and boxed the selected row's text inside its
    /// outline. The plain background is what the marker's fill already looks like.
    ///
    /// It reaches ``RowMenuBacking/outset`` into the row's horizontal margins, so the lifted text is
    /// not set flush against the edges of its surface. The negative padding takes that back out of
    /// the layout, so the row is measured and placed exactly as before.
    ///
    /// A plain `contextMenu` on the Mac, where the menu opens at the pointer and lifts nothing.
    func rowContextMenu<MenuItems: View>(@ViewBuilder menuItems: () -> MenuItems) -> some View {
        #if os(macOS)
        contextMenu(menuItems: menuItems)
        #else
        padding(.horizontal, RowMenuBacking.outset)
            .background(.background)
            .contextMenu(menuItems: menuItems)
            .padding(.horizontal, -RowMenuBacking.outset)
        #endif
    }

    /// Suppresses the backing list's own selection fill, so ``SelectionMarker`` is the only marking.
    ///
    /// `listRowBackground` alone is not enough on macOS: the table draws its selection over the
    /// row's background, so the accent fill would sit on top of the marker and nothing would have
    /// changed. `NSTableView.selectionHighlightStyle` is what actually turns it off, and reaching
    /// the table is what this does.
    ///
    /// A no-op on iOS, where the default selection is already an unemphasised fill — the marker's
    /// outline is then the whole of the change, drawn over a fill of the same intent.
    func plainListSelection() -> some View {
        background { PlainListSelection() }
    }
}

#if os(macOS)
/// Finds the list it is planted behind and stops it drawing its own selection.
///
/// Planted **once**, in the list's background, and never per row: attaching an
/// `NSViewRepresentable` to every row's background is fatal on macOS 26 — the window is created and
/// correctly titled but never displays — which `TimelineFoldReader` documents in full.
///
/// Re-applied from `layout()` rather than set once. SwiftUI owns this table and rebuilds its
/// configuration as the list changes; the setter is idempotent, so asking again costs a comparison
/// and covers the case where it has been reset underneath us.
private struct PlainListSelection: NSViewRepresentable {

    func makeNSView(context: Context) -> NSView {
        ProbeView()
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class ProbeView: NSView {

        /// Held weakly, and held at all so the search below runs once rather than per layout pass.
        ///
        /// The search walks the whole window's view tree, and `layout()` is called while the list
        /// scrolls. Doing it there unconditionally is a recursive walk of every view in the app a
        /// few dozen times a second — the fold reader caches for exactly the same reason.
        private weak var table: NSTableView?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
        }

        override func layout() {
            super.layout()
            apply()
        }

        /// Re-applied rather than set once: SwiftUI owns this table and rebuilds its configuration
        /// as the list changes. The setter is idempotent, so asking again costs a comparison.
        private func apply() {
            if table == nil { table = findTable() }
            guard let table, table.selectionHighlightStyle != .none else { return }
            table.selectionHighlightStyle = .none
        }

        /// The table this probe is behind.
        ///
        /// `enclosingScrollView` first, which is exact when the background sits inside the list's
        /// own scroll view. Otherwise the window is searched and disambiguated by overlap, because
        /// the sidebar is a table too and taking the first one found would restyle the wrong
        /// column — the same search, and the same reason for it, as `TimelineFoldReader`.
        private func findTable() -> NSTableView? {
            if let direct = enclosingScrollView?.documentView as? NSTableView { return direct }

            guard let root = window?.contentView else { return nil }
            let mine = convert(bounds, to: nil)
            guard !mine.isEmpty else { return nil }

            var best: (table: NSTableView, overlap: CGFloat)?
            for scrollView in Self.scrollViews(in: root) {
                guard let table = scrollView.documentView as? NSTableView else { continue }
                let area = scrollView.convert(scrollView.bounds, to: nil).intersection(mine)
                let overlap = area.width * area.height
                guard overlap > 0, overlap > (best?.overlap ?? 0) else { continue }
                best = (table, overlap)
            }
            return best?.table
        }

        private static func scrollViews(in view: NSView) -> [NSScrollView] {
            var found: [NSScrollView] = []
            if let scrollView = view as? NSScrollView { found.append(scrollView) }
            for subview in view.subviews {
                found.append(contentsOf: scrollViews(in: subview))
            }
            return found
        }
    }
}
#else
/// Nothing to suppress on iOS: the default row selection is already an unemphasised fill, and
/// `listRowBackground` draws over it.
private struct PlainListSelection: View {
    var body: some View { Color.clear }
}
#endif

/// The surface ``SwiftUI/View/rowContextMenu(menuItems:)`` lifts an item row on.
enum RowMenuBacking {

    /// How far the surface reaches past the row's content on each side. Less than the margin a
    /// row is inset by on iOS, so the surface never reaches the selection marker's outline.
    static let outset: CGFloat = 12
}

/// The line between two timeline items.
enum RowSeparator {

    /// Whether a line is drawn under `row`.
    ///
    /// Only *between* items, so never under the last one, and never against the selected item on
    /// either side: its marker already sets it apart, and a line running along the marker's edge
    /// reads as a second outline.
    static func isShown(below row: Int, count: Int, selectedRow: Int?) -> Bool {
        guard row >= 0, row < count - 1 else { return false }
        guard let selectedRow else { return true }
        return row != selectedRow && row + 1 != selectedRow
    }

    /// The rows whose line has to be redrawn when the selection moves between these two.
    static func rowsAffected(bySelectionChangeFrom old: Int?, to new: Int?) -> Set<Int> {
        var rows = Set<Int>()
        for selected in [old, new].compactMap({ $0 }) {
            rows.insert(selected)
            rows.insert(selected - 1)
        }
        return rows.filter { $0 >= 0 }
    }
}
