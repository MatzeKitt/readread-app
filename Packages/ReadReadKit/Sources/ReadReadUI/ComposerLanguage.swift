import Foundation
import SwiftUI

/// The languages a post can be marked as written in.
///
/// Mastodon records a language per post and uses it to show the post only to people who read that
/// language, when they have said which ones they do. Left to itself, the instance takes the
/// account's default posting language, or guesses from the text, so a reader who writes in more
/// than one language has their replies filed under the wrong one.
enum ComposerLanguage {

    /// One entry in the picker.
    struct Choice: Hashable, Identifiable {
        /// The ISO 639 code Mastodon expects.
        let code: String
        /// The language's name in the reader's own language.
        let name: String

        var id: String { code }
    }

    /// The choices, in two groups: the likely ones first, then every language.
    ///
    /// - Parameters:
    ///   - suggested: Codes to put at the top — the post being answered, or the post being
    ///     edited — in this order and ahead of the reader's own languages. Nils are skipped.
    ///   - preferredLanguages: The reader's languages, as the system lists them (`de-DE`, `en`).
    ///   - locale: What the names are written in.
    static func choices(
        suggested: [String?],
        preferredLanguages: [String] = Locale.preferredLanguages,
        locale: Locale = .current
    ) -> (suggested: [Choice], all: [Choice]) {
        var seen = Set<String>()
        let top = (suggested.compactMap { $0 } + preferredLanguages)
            .compactMap { code(from: $0) }
            .filter { seen.insert($0).inserted }
            .compactMap { choice(for: $0, in: locale) }

        // Two-letter codes only: ISO 639-1 is what Mastodon accepts for nearly every language,
        // and the three-letter list is thousands long. A three-letter code a post already carries
        // still appears among the suggestions above.
        let all = Locale.LanguageCode.isoLanguageCodes
            .map(\.identifier)
            .filter { $0.count == 2 }
            .compactMap { choice(for: $0, in: locale) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

        return (top, all)
    }

    /// The language part of a code or a locale identifier, lowercased: `de` from `de-DE`, `pt` from
    /// `pt_BR`. Nil when there is nothing usable.
    static func code(from identifier: String) -> String? {
        let language = identifier
            .split(whereSeparator: { $0 == "-" || $0 == "_" })
            .first
            .map { $0.lowercased() } ?? ""
        guard (2...3).contains(language.count), language.allSatisfy(\.isLetter) else { return nil }
        return language
    }

    /// A choice for a code, or nil for one the system has no name for.
    private static func choice(for code: String, in locale: Locale) -> Choice? {
        guard let name = locale.localizedString(forLanguageCode: code), name.lowercased() != code else {
            return nil
        }
        // Some languages write their names in lower case (`anglais`); a list item starts with a
        // capital either way. Only the first letter, so `Norwegian Bokmål` keeps its own.
        return Choice(code: code, name: name.prefix(1).uppercased(with: locale) + name.dropFirst())
    }
}

/// Which language a post is written in.
///
/// Nil is *Automatic*: the instance decides, as it did before there was a choice.
struct ComposerLanguagePicker: View {

    @Binding var selection: String?

    /// Codes to offer first; see ``ComposerLanguage/choices(suggested:preferredLanguages:locale:)``.
    let suggested: [String?]

    /// Whether *Automatic* is on offer. Not when editing a post that already has a language: the
    /// instance keeps a post's language when none is sent, so the choice would not do what it says.
    var allowsAutomatic = true

    var body: some View {
        let choices = ComposerLanguage.choices(suggested: suggested)

        Picker("Language", selection: $selection) {
            if allowsAutomatic {
                Text("Automatic").tag(String?.none)
            }

            // Sections without headers: a separator in the Mac's pop-up menu, a group in the iOS
            // list. The likely languages come first, so the common choice is never a scroll away.
            Section {
                ForEach(choices.suggested) { choice in
                    Text(choice.name).tag(Optional(choice.code))
                }
            }
            Section {
                ForEach(choices.all) { choice in
                    Text(choice.name).tag(Optional(choice.code))
                }
            }
        }
        #if os(iOS)
        // A menu of nearly two hundred languages does not fit on a phone; a list that is pushed
        // onto the sheet's own navigation stack does, and scrolls.
        .pickerStyle(.navigationLink)
        #endif
    }
}
