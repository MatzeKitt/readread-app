import SwiftUI
import Testing

@testable import ReadReadUI

/// What makes the timeline rebuild its rows after the system appearance changes.
@Suite("RowAppearance")
struct RowAppearanceTests {

    @Test("Switching between light and dark is a change")
    func colorScheme() {
        var light = EnvironmentValues()
        light.colorScheme = .light
        var dark = light
        dark.colorScheme = .dark

        #expect(RowAppearance(light) != RowAppearance(dark))
    }

    @Test("Switching to increased contrast is a change")
    func contrast() {
        var standard = EnvironmentValues()
        standard.colorScheme = .dark
        var increased = standard
        increased._colorSchemeContrast = .increased

        #expect(RowAppearance(standard) != RowAppearance(increased))
    }

    @Test("A change that leaves the colours alone is not")
    func unrelated() {
        var before = EnvironmentValues()
        before.colorScheme = .dark
        var after = before
        after.lineLimit = 3

        #expect(RowAppearance(before) == RowAppearance(after))
    }
}
