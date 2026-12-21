import Foundation
import Testing

@testable import ReadReadSupport

@Suite("TrackingParameters")
struct TrackingParametersTests {

    private func cleaned(_ string: String) -> String {
        TrackingParameters.removing(from: URL(string: string)!).absoluteString
    }

    @Test("Campaign parameters are removed and the rest keep their order")
    func removesCampaignParameters() {
        #expect(cleaned("https://example.com/post?utm_source=rss&id=7&utm_medium=feed&page=2")
            == "https://example.com/post?id=7&page=2")
    }

    @Test("A query left with nothing in it is removed along with its question mark")
    func dropsEmptyQuery() {
        #expect(cleaned("https://example.com/post?utm_source=rss&utm_campaign=weekly")
            == "https://example.com/post")
    }

    @Test("The fragment survives")
    func keepsFragment() {
        #expect(cleaned("https://example.com/post?fbclid=IwAR0abc#comments")
            == "https://example.com/post#comments")
    }

    @Test(
        "Known click identifiers are removed",
        arguments: [
            "fbclid", "gclid", "msclkid", "igshid", "mc_cid", "mc_eid", "_hsenc", "__hstc",
            "mkt_tok", "pk_campaign", "at_medium", "at_campaign", "mtm_source", "utm_content", "_gl", "yclid", "ttclid",
        ]
    )
    func removesClickIdentifier(_ name: String) {
        #expect(cleaned("https://example.com/a?\(name)=x&q=widgets") == "https://example.com/a?q=widgets")
    }

    @Test("Names are compared without regard to case")
    func ignoresCase() {
        #expect(cleaned("https://example.com/a?UTM_Source=rss&FBCLID=x&q=1") == "https://example.com/a?q=1")
    }

    @Test(
        "Parameters that only look like trackers, or are trackers on one site only, stay",
        arguments: [
            "https://example.com/a?ref=home",
            "https://example.com/a?source=feed",
            "https://youtu.be/abc?si=xyz",
            "https://example.com/a?utm_=1",
            "https://example.com/a?utm=1",
            "https://example.com/a?pk_id=1",
            "https://example.com/a?q=utm_source",
        ]
    )
    func keepsLookalikes(_ string: String) {
        #expect(cleaned(string) == string)
    }

    @Test("The encoding of the parameters that stay is left exactly as it was")
    func preservesEncoding() {
        #expect(cleaned("https://example.com/s?q=a%20b%2Bc&utm_source=x&sig=AbC%3D%3D")
            == "https://example.com/s?q=a%20b%2Bc&sig=AbC%3D%3D")
    }

    @Test("A percent-encoded tracker name is still recognised")
    func decodesNames() {
        #expect(cleaned("https://example.com/a?utm%5Fsource=x&q=1") == "https://example.com/a?q=1")
    }

    @Test("A link without trackers is returned untouched, odd query and all")
    func untouchedWithoutTrackers() {
        let url = URL(string: "https://example.com/a?b&&c=&=d")!
        #expect(TrackingParameters.removing(from: url) == url)
    }

    @Test("Only web links are cleaned")
    func onlyWebSchemes() {
        let mail = "mailto:someone@example.com?subject=Hi&utm_source=rss"
        #expect(cleaned(mail) == mail)
    }
}
