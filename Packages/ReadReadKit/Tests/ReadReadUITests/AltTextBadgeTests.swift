import Foundation
import ReadReadModel
import Testing

@testable import ReadReadUI

/// `Testing` exports an `Attachment` of its own, so the model's has to be named explicitly.
private typealias MediaAttachment = ReadReadModel.Attachment

/// When a media tile carries the "ALT" mark.
///
/// `@MainActor` because `AltTextBadge` is a `View`, which carries main-actor isolation onto its
/// static helpers too.
@Suite("Alt text badge")
@MainActor
struct AltTextBadgeTests {

    private func attachment(_ kind: MediaAttachment.Kind = .image, describedAs: String?) -> MediaAttachment {
        MediaAttachment(
            url: URL(string: "https://cdn.example.com/a.jpg")!,
            kind: kind,
            describedAs: describedAs
        )
    }

    @Test("A described attachment is marked", arguments: [
        MediaAttachment.Kind.image,
        .gifv,
        .video,
    ])
    func describedIsMarked(kind: ReadReadModel.Attachment.Kind) {
        #expect(AltTextBadge.applies(to: attachment(kind, describedAs: "A cat asleep on a keyboard")))
    }

    @Test("An undescribed attachment is not")
    func undescribedIsNot() {
        #expect(!AltTextBadge.applies(to: attachment(describedAs: nil)))
    }

    /// Some clients send a blank description rather than none, and a mark promising text that
    /// turns out to be a space is worse than no mark at all.
    @Test("A blank description does not count", arguments: ["", " ", "\n\t "])
    func blankIsNot(description: String) {
        #expect(!AltTextBadge.applies(to: attachment(describedAs: description)))
    }
}
