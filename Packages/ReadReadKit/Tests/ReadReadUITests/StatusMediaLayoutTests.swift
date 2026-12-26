import Foundation
import ReadReadModel
import SwiftUI
import Testing

@testable import ReadReadUI

/// `Testing` exports an `Attachment` of its own, so the model's has to be named explicitly.
private typealias MediaAttachment = ReadReadModel.Attachment

/// How a post's media is laid out, in a timeline row and in the reading pane.
///
/// `@MainActor` because the views under test are `View`s, and SwiftUI's `View` carries main-actor
/// isolation onto the whole conforming type — including its static helpers. Calling one from a
/// nonisolated test context is only a *warning* at compile time and a `SIGTRAP` at run time, which
/// is not a pleasant thing to diagnose from a test that reports nothing at all.
@Suite("Post media layout")
@MainActor
struct StatusMediaLayoutTests {

    private func image(_ name: String, width: Int? = 1_200, height: Int? = 800) -> MediaAttachment {
        // A file that does not exist, so laying it out never reaches for the network.
        MediaAttachment(
            url: URL(fileURLWithPath: "/nonexistent/\(name).jpg"),
            kind: .image,
            width: width,
            height: height
        )
    }

    // MARK: - Rows

    @Test("One picture takes the row to itself")
    func oneFillsTheRow() {
        let rows = StatusMediaStrip.rows(of: [image("a")])

        #expect(rows.count == 1)
        #expect(rows[0].count == 1)
    }

    @Test("Two share the row")
    func twoShareTheRow() {
        let rows = StatusMediaStrip.rows(of: [image("a"), image("b")])

        #expect(rows.count == 1)
        #expect(rows[0].count == 2)
    }

    /// The odd case, and the reason this is not a two-column grid: a grid gives the third picture
    /// half the width and leaves the other half empty.
    @Test("Three put the last one across the full width")
    func threeSpanTheLast() {
        let rows = StatusMediaStrip.rows(of: [image("a"), image("b"), image("c")])

        #expect(rows.map { $0.count } == [2, 1])
    }

    @Test("Four make two rows of two")
    func fourMakeAGrid() {
        let rows = StatusMediaStrip.rows(of: (1...4).map { image("\($0)") })

        #expect(rows.map { $0.count } == [2, 2])
    }

    /// Each tile has to be able to open the viewer at *itself*, so the offsets must survive being
    /// chunked into rows.
    @Test("Every tile keeps its place in the post")
    func offsetsSurviveChunking() {
        let rows = StatusMediaStrip.rows(of: (1...4).map { image("\($0)") })

        #expect(rows.flatMap { $0 }.map { $0.offset } == [0, 1, 2, 3])
    }

    @Test("Nothing in, nothing out")
    func emptyMakesNoRows() {
        #expect(StatusMediaStrip.rows(of: []).isEmpty)
    }

    // MARK: - One picture's frame

    @Test("A picture takes the full width and the height its shape needs", arguments: [
        (1_200, 800, 400),
        (800, 1_200, 900),
        (900, 900, 600),
        // A long screenshot is not capped: the whole of it is what was asked for.
        (500, 2_500, 3_000),
    ])
    func fullWidthAndHeight(width: Int, height: Int, expected: CGFloat) {
        let frame = MediaFrame(
            aspectRatio: MediaAspect.ratio(for: image("a", width: width, height: height)),
            fallbackHeight: 210
        )
        let size = frame.size(forWidth: 600)

        #expect(size.width == 600)
        #expect(abs(size.height - expected) < 0.01)
    }

    @Test("A picture the server did not measure keeps the width and a fixed height")
    func unmeasuredUsesTheFallback() {
        let frame = MediaFrame(
            aspectRatio: MediaAspect.ratio(for: image("a", width: nil, height: nil)),
            fallbackHeight: 210
        )

        #expect(frame.size(forWidth: 600) == CGSize(width: 600, height: 210))
    }

    /// SwiftUI asks for an ideal and a maximum size too, and an infinite answer breaks the layout
    /// of everything around it.
    @Test("The frame is finite whatever width is proposed", arguments: [nil, .infinity, 0] as [CGFloat?])
    func alwaysFinite(width: CGFloat?) {
        let size = MediaFrame(aspectRatio: 1.5, fallbackHeight: 210).size(forWidth: width)

        #expect(size.width.isFinite && size.width >= 0)
        #expect(size.height.isFinite && size.height >= 0)
    }

    // MARK: - The whole block

    #if os(macOS)
    /// Measured the way the Mac's timeline measures its rows. See `TimelineTableView`.
    private func height(of view: some View, width: CGFloat) -> CGFloat {
        NSHostingController(rootView: view)
            .sizeThatFits(in: NSSize(width: width, height: .greatestFiniteMagnitude))
            .height
    }

    @Test("In the list, only a picture on its own is shown whole")
    func listLayout() {
        let portrait = image("a", width: 800, height: 1_200)
        func strip(_ count: Int) -> StatusMediaStrip {
            StatusMediaStrip(attachments: Array(repeating: portrait, count: count), isSensitive: false)
        }

        #expect(abs(height(of: strip(1), width: 600) - 900) < 1)
        // Tiles of 132 points, three points apart.
        #expect(abs(height(of: strip(2), width: 600) - 132) < 1)
        #expect(abs(height(of: strip(3), width: 600) - 267) < 1)
        #expect(abs(height(of: strip(4), width: 600) - 267) < 1)
    }

    @Test("In the reading pane, only a picture on its own is shown whole")
    func readerLayout() {
        func grid(_ count: Int) -> AttachmentGrid {
            AttachmentGrid(attachments: (0..<count).map { image("\($0)", width: 800, height: 1_200) })
        }

        #expect(abs(height(of: grid(1), width: 600) - 900) < 1)
        // Tiles of 160 points, eight points apart.
        #expect(abs(height(of: grid(2), width: 600) - 160) < 1)
        #expect(abs(height(of: grid(4), width: 600) - 328) < 1)
    }

    @Test("Sensitive media still draws no picture in the list")
    func sensitiveStaysHidden() {
        let strip = StatusMediaStrip(attachments: [image("a")], isSensitive: true)

        #expect(height(of: strip, width: 600) < 40)
    }
    #endif
}
