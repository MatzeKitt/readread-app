import Foundation
import Testing

@testable import ReadReadUI

@Suite("Composer language")
struct ComposerLanguageTests {

    private let english = Locale(identifier: "en_US")

    @Test(
        "The language is taken from a code or a locale identifier",
        arguments: [("de", "de"), ("de-DE", "de"), ("pt_BR", "pt"), ("EN", "en"), ("zh-Hant-TW", "zh"), ("tok", "tok")]
    )
    func codeFromIdentifier(_ identifier: String, _ expected: String) {
        #expect(ComposerLanguage.code(from: identifier) == expected)
    }

    @Test("Nothing usable gives no code", arguments: ["", "x", "1234", "de1"])
    func unusableIdentifier(_ identifier: String) {
        #expect(ComposerLanguage.code(from: identifier) == nil)
    }

    /// The post being answered leads, the reader's own languages follow, and nothing is listed
    /// twice — `en-GB` and `en-US` are one language to Mastodon.
    @Test("Suggestions put the post's language first, then the reader's, once each")
    func suggestionsAreOrderedAndUnique() {
        let choices = ComposerLanguage.choices(
            suggested: ["fr", nil],
            preferredLanguages: ["de-DE", "en-GB", "en-US", "fr"],
            locale: english
        )

        #expect(choices.suggested.map(\.code) == ["fr", "de", "en"])
        #expect(choices.suggested.map(\.name) == ["French", "German", "English"])
    }

    @Test("A code the system cannot name is left out")
    func unnamedCodeIsDropped() {
        let choices = ComposerLanguage.choices(suggested: ["qq"], preferredLanguages: [], locale: english)
        #expect(choices.suggested.isEmpty)
    }

    @Test("Every language is listed once, by name, in alphabetical order")
    func allLanguages() {
        let all = ComposerLanguage.choices(suggested: [], preferredLanguages: [], locale: english).all

        #expect(all.count > 100)
        #expect(Set(all.map(\.code)).count == all.count)
        #expect(all.allSatisfy { $0.code.count == 2 })
        #expect(all.map(\.name) == all.map(\.name).sorted { $0.localizedStandardCompare($1) == .orderedAscending })
        #expect(all.contains(ComposerLanguage.Choice(code: "de", name: "German")))
    }

    @Test("Names are written in the reader's language and start with a capital")
    func namesFollowTheLocale() {
        let french = ComposerLanguage.choices(suggested: ["en"], preferredLanguages: [], locale: Locale(identifier: "fr_FR"))
        #expect(french.suggested.first?.name == "Anglais")
    }
}
