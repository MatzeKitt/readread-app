import Testing

@testable import ReadReadUI

/// Where Shift-Return breaks the line in a composer, and where it leaves the cursor.
///
/// `@MainActor` because `ComposerTextSection` is a `View`, which carries main-actor isolation onto
/// its static helpers too.
@Suite("Composer line break")
@MainActor
struct ComposerLineBreakTests {

    /// Breaks the line with `selected` characters selected, and returns the text on either side of
    /// the cursor.
    private func breakLine(in text: String, at selected: Range<Int>?) -> [String] {
        let range = selected.map { offsets in
            text.index(text.startIndex, offsetBy: offsets.lowerBound)
                ..< text.index(text.startIndex, offsetBy: offsets.upperBound)
        }
        let (edited, cursor) = ComposerTextSection.breakingLine(in: text, at: range)
        return [String(edited[..<cursor]), String(edited[cursor...])]
    }

    @Test("At the end, the cursor follows the line break", arguments: ["", "Hello", "Hello\n", "Hi 🇩🇪"])
    func atTheEnd(text: String) {
        #expect(breakLine(in: text, at: text.count..<text.count) == [text + "\n", ""])
    }

    @Test("In the middle, the rest of the text moves to the new line")
    func inTheMiddle() {
        #expect(breakLine(in: "Hello", at: 3..<3) == ["Hel\n", "lo"])
        #expect(breakLine(in: "a🇩🇪b", at: 2..<2) == ["a🇩🇪\n", "b"])
    }

    @Test("A selection is replaced")
    func replacingASelection() {
        #expect(breakLine(in: "Hello", at: 1..<4) == ["H\n", "o"])
        #expect(breakLine(in: "Hello", at: 0..<5) == ["\n", ""])
    }

    @Test("Without a usable selection, the line breaks at the end")
    func withoutASelection() {
        #expect(breakLine(in: "Hello", at: nil) == ["Hello\n", ""])

        // The selection of a longer text than the one there is now.
        let longer = "Hello there"
        let stale = longer.endIndex..<longer.endIndex
        let (edited, cursor) = ComposerTextSection.breakingLine(in: "Hello", at: stale)
        #expect(edited == "Hello\n")
        #expect(cursor == edited.endIndex)
    }

    /// SwiftUI compares positions by their raw number, so the one it is given must not be past the
    /// end of a text counted in UTF-16.
    @Test("The cursor handed to the field is counted in UTF-16", arguments: [
        "Hello", "äb", "a🇩🇪b", "äöüäöüb", "👍🏽👍🏽 abc",
    ])
    func cursorForTheField(text: String) {
        let beforeLast = text.index(before: text.endIndex)
        let (edited, cursor) = ComposerTextSection.breakingLine(in: text, at: beforeLast..<beforeLast)
        let index = ComposerTextSection.fieldIndex(of: cursor, in: edited)

        // In an ASCII string, a position's number is the same in every encoding.
        let ruler = String(repeating: " ", count: edited.utf16.count)
        #expect(ruler.distance(from: ruler.startIndex, to: index) == edited.utf16.count - 1)
    }

    /// The field hands the cursor it was given back as its selection.
    @Test("A second line break goes right after the first", arguments: [
        "Hello", "äb", "a🇩🇪b", "äöüäöüb", "👍🏽👍🏽 abc",
    ])
    func breakingTwice(text: String) {
        for offset in 0...text.count {
            let position = text.index(text.startIndex, offsetBy: offset)
            let (once, first) = ComposerTextSection.breakingLine(in: text, at: position..<position)
            let index = ComposerTextSection.fieldIndex(of: first, in: once)
            let (twice, second) = ComposerTextSection.breakingLine(in: once, at: index..<index)
            #expect(String(twice[..<second]) == text.prefix(offset) + "\n\n")
            #expect(String(twice[second...]) == String(text[position...]))
        }
    }
}
