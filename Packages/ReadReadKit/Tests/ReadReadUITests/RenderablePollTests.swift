import Foundation
import MastodonAPI
import ReadReadModel
import Testing

@testable import ReadReadUI

@Suite("RenderablePoll")
struct RenderablePollTests {

    private func poll(
        _ votes: [Int?],
        total: Int,
        multiple: Bool = false,
        expired: Bool = false
    ) -> RenderablePoll {
        let options = votes
            .map { count in #"{"title":"o","votes_count":\#(count.map(String.init) ?? "null")}"# }
            .joined(separator: ",")
        let json = """
        {
          "id": "1",
          "expires_at": null,
          "expired": \(expired),
          "multiple": \(multiple),
          "votes_count": \(total),
          "voters_count": null,
          "options": [\(options)]
        }
        """
        // Built through the real decoder so the fixture cannot drift from the wire shape.
        let decoded = try! JSONDecoder.mastodon.decode(MastodonPoll.self, from: Data(json.utf8))
        return RenderablePoll(MastodonIngestPlanner.poll(from: decoded)!)
    }

    @Test("A single-choice poll's bars are shares of the total")
    func singleChoiceShares() {
        let subject = poll([6, 3, 1], total: 10)

        #expect(subject.share(of: subject.options[0]) == 0.6)
        #expect(subject.share(of: subject.options[2]) == 0.1)
    }

    @Test("A multiple-choice poll's bars are relative to the leading option")
    func multipleChoiceShares() {
        // Options sum to more than the total, because each voter picks several. Dividing by the
        // total gives shares over 100% and bars wider than the row they sit in.
        let subject = poll([8, 4, 2], total: 10, multiple: true)

        #expect(subject.share(of: subject.options[0]) == 1)
        #expect(subject.share(of: subject.options[1]) == 0.5)
    }

    @Test("Percentages stay relative to the total even when bars are not")
    func percentagesUseTheTotal() throws {
        let subject = poll([8, 4, 2], total: 10, multiple: true)
        // The label answers "what share of voters chose this", which is the total — only the bar's
        // geometry needs the other denominator.
        #expect(try #require(subject.percentage(of: subject.options[0])) == 0.8)
    }

    @Test("A running poll with hidden tallies shows no bars")
    func hiddenTalliesShowNothing() {
        let subject = poll([nil, nil], total: 10)

        // Nil, not zero: drawing empty bars would state a result the server declined to give.
        #expect(!subject.showsResults)
        #expect(subject.share(of: subject.options[0]) == nil)
        #expect(subject.percentage(of: subject.options[0]) == nil)
    }

    @Test("A poll nobody voted in does not divide by zero")
    func emptyPoll() {
        let subject = poll([0, 0], total: 0)

        #expect(subject.share(of: subject.options[0]) == 0)
        #expect(subject.percentage(of: subject.options[0]) == 0)
    }

    /// The list keeps a row long after it was fetched, so the server's `expired` can be stale.
    @Test("A poll whose end has passed reads as ended even if the snapshot says running")
    func pastExpiryHasEnded() throws {
        var subject = poll([1, 2], total: 3)
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        #expect(!subject.hasEnded(at: now))

        subject.expiresAt = now.addingTimeInterval(3_600)
        #expect(!subject.hasEnded(at: now))

        subject.expiresAt = now.addingTimeInterval(-3_600)
        #expect(subject.hasEnded(at: now))

        // And the server's own answer stands regardless of the date.
        #expect(poll([1], total: 1, expired: true).hasEnded(at: now))
    }

    @Test("A poll in the store reads the same as the one it was mapped from")
    func storedPollMatchesNetwork() {
        let fromNetwork = poll([nil, nil], total: 4, multiple: true)
        let fromStore = RenderablePoll(StatusPoll(
            id: "1",
            options: [StatusPoll.Option(title: "o"), StatusPoll.Option(title: "o")],
            votesCount: 4,
            allowsMultiple: true
        ))

        #expect(fromStore == fromNetwork)
    }

    @Test("An option cannot exceed a full bar")
    func shareIsClamped() {
        // A tally larger than the reported total is inconsistent, but it comes from someone else's
        // server and must not draw outside its row.
        let subject = poll([12], total: 10)
        #expect(subject.share(of: subject.options[0]) == 1)
    }
}
