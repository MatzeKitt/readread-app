import Foundation
import MastodonAPI
import SwiftUI

/// The part of a composer where the post is written: its content warning, its text, and the
/// counter beneath them.
///
/// Shared by the reply composer and the edit sheet, so the two write a post the same way — the
/// same field, the same Shift-Return, the same counting rules.
struct ComposerTextSection: View {

    /// What the field is called: shown above it, and read by VoiceOver.
    let label: LocalizedStringResource

    /// The placeholder, while the field is empty.
    let prompt: LocalizedStringKey

    @Binding var text: String
    @Binding var spoilerText: String
    @Binding var showsContentWarning: Bool

    /// Where the cursor is in `text`, so Shift-Return can break the line there and not at the end.
    @State private var selection: TextSelection?

    var body: some View {
        Section {
            if showsContentWarning {
                TextField("Content warning", text: $spoilerText)
            }

            // A grouped form on the Mac lays a field out as a settings row: its label on the left,
            // its text pushed to the trailing edge. That suits a short value, not a paragraph, so
            // the label sits above and the text starts where it is read from.
            VStack(alignment: .leading, spacing: 6) {
                // Only for the eye: the field carries the same label for VoiceOver, which would
                // otherwise read it twice.
                Text(label)
                    .accessibilityHidden(true)

                // `axis: .vertical` rather than a `TextEditor`: inside a `Form` a `TextEditor`
                // brings its own scroll view and its own inset, which reads as a box dropped into
                // the sheet. A vertical field grows with the text and is still a field.
                TextField(
                    label,
                    text: $text,
                    selection: $selection,
                    prompt: Text(prompt),
                    axis: .vertical
                )
                .lineLimit(6...16)
                .labelsHidden()
                .multilineTextAlignment(.leading)
                // Shift-Return is where a new line is expected, from every other chat and compose
                // box. The field itself only knows Option-Return for that, and a plain Return still
                // ends editing as before.
                .onKeyPress(.return, phases: .down) { press in
                    guard press.modifiers == .shift else { return .ignored }
                    insertNewline()
                    return .handled
                }
            }
        } footer: {
            footer
        }
    }

    @ViewBuilder
    private var footer: some View {
        HStack {
            Button(showsContentWarning ? "Remove Content Warning" : "Add Content Warning") {
                withAnimation {
                    showsContentWarning.toggle()
                    if !showsContentWarning { spoilerText = "" }
                }
            }
            .font(.footnote)

            Spacer()

            Text("\(remaining)")
                .monospacedDigit()
                // Only coloured once it is a problem. A counter that is always tinted is a counter
                // nobody reads by the time it matters.
                .foregroundStyle(remaining < 0 ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                .accessibilityLabel(
                    remaining < 0
                        ? Text("^[\(-remaining) character](inflect: true) over the limit")
                        : Text("^[\(remaining) character](inflect: true) left")
                )
        }
    }

    /// How much room is left, by the instance's counting rules — see ``MastodonPostLength``.
    private var remaining: Int {
        MastodonPostLength.defaultLimit - MastodonPostLength.count(
            text: text,
            spoilerText: showsContentWarning ? spoilerText : ""
        )
    }

    /// Breaks the line at the cursor, replacing whatever is selected, as typing would.
    ///
    /// Everything is worked out on a copy and written back once. While SwiftUI handles a key press,
    /// reading `text` again after changing it still returns the old text, and a cursor placed with
    /// that one is past its end — which crashed the app whenever the line was broken at the end.
    private func insertNewline() {
        var selected: Range<String.Index>?
        if case .selection(let range) = selection?.indices { selected = range }

        let (edited, cursor) = Self.breakingLine(in: text, at: selected)
        text = edited
        selection = TextSelection(insertionPoint: Self.fieldIndex(of: cursor, in: edited))
    }

    /// The same position, counted the way the text field counts it.
    ///
    /// The field's own text is counted in UTF-16, a Swift string in UTF-8, and SwiftUI compares the
    /// two numbers as they are. Past an emoji or a few umlauts the UTF-8 one can exceed the end of
    /// the field's text, and the cursor is then put there.
    ///
    /// A string that comes from an `NSString` made of UTF-16 keeps counting that way, and so do its
    /// indices. They also say so, which matters because the field hands this one back as its
    /// selection: the next line break has to find the same position in the Swift string with it.
    static func fieldIndex(of index: String.Index, in text: String) -> String.Index {
        let units = Array(text.utf16)
        let fieldText = NSString(characters: units, length: units.count) as String
        return String.Index(utf16Offset: index.utf16Offset(in: text), in: fieldText)
    }

    /// The text with the selected range replaced by a line break, and the cursor position after it,
    /// as an index into the new text.
    ///
    /// Without a usable selection — none reported yet, several ranges, or indices that no longer
    /// belong to the text — the line break goes at the end, which is where the cursor almost always
    /// is while a post is being written.
    static func breakingLine(
        in text: String,
        at selected: Range<String.Index>?
    ) -> (text: String, cursor: String.Index) {
        var range = text.endIndex..<text.endIndex
        if let selected, selected.lowerBound >= text.startIndex, selected.upperBound <= text.endIndex {
            range = selected
        }
        let head = text[..<range.lowerBound] + "\n"
        let edited = String(head + text[range.upperBound...])
        // Counted in UTF-8 rather than characters, which can merge across the seam.
        return (edited, edited.utf8.index(edited.startIndex, offsetBy: head.utf8.count))
    }
}
