import ReadReadModel
import SwiftUI

/// The small "ALT" mark in the lower right corner of a media tile whose author described it.
///
/// It only says *that* there is a description, not what it is. The text itself is in the tile's
/// tooltip and accessibility label and under the picture in the viewer; a tile a couple of hundred
/// points wide is no place to print a paragraph. What the mark answers is whether opening the
/// picture will come with words, which matters most to the readers who depend on them.
struct AltTextBadge: View {

    /// Whether the attachment carries a description worth announcing.
    ///
    /// Whitespace does not count: some clients send an empty or blank description rather than
    /// none, and a mark promising text that turns out to be a space is worse than no mark.
    static func applies(to attachment: Attachment) -> Bool {
        guard let description = attachment.describedAs else { return false }
        return !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        // Verbatim: "ALT" is the mark every Mastodon client uses, in German as much as in English,
        // and it is recognised as a symbol rather than read as a word.
        Text(verbatim: "ALT")
            .mediaBadge()
            // Hidden from VoiceOver, which already reads the description itself as the tile's
            // label. Announcing "ALT" before it would only say the same thing less usefully.
            .accessibilityHidden(true)
    }
}

extension View {

    /// The look of a small label laid over a media tile: white on a dark capsule, so it reads on
    /// any picture, light or dark.
    func mediaBadge() -> some View {
        font(.caption2.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(.black.opacity(0.55), in: .capsule)
    }
}
