import Foundation

/// The query parameters that exist only to tell a site where a visitor came from.
///
/// Feeds and posts are full of them — newsletters tag every link with `utm_source`, a post shared
/// from Facebook keeps its `fbclid` — and they mean nothing to the page itself. Every link that
/// leaves the app goes through ``removing(from:)`` first: opened, copied, shared, or fetched for
/// the full page. The stored item keeps the link as its source sent it, so this is applied on the
/// way out rather than on ingest, and reaches items that were stored before it existed.
///
/// The list is deliberately conservative. A parameter is on it only if it is a known tracker
/// everywhere; a name that is tracking on one site and meaningful on another — `ref`, `source`,
/// `si` — stays, because a link that no longer works is worse than one that reports a click.
public enum TrackingParameters {

    /// Whole families, matched as a prefix: Google Analytics campaigns (`utm_source`,
    /// `utm_medium`, …) and Matomo's (`mtm_campaign`, …).
    static let prefixes: [String] = ["utm_", "mtm_"]

    /// Single names, compared case-insensitively.
    static let names: Set<String> = [
        // Ad click identifiers: Google, DoubleClick, Microsoft, Facebook, Instagram, Twitter/X,
        // TikTok, LinkedIn, Yandex.
        "gclid", "gclsrc", "dclid", "gbraid", "wbraid", "gad_source", "srsltid",
        "msclkid",
        "fbclid",
        "igshid",
        "twclid",
        "ttclid",
        "li_fat_id",
        "yclid", "ymclid",
        // Google Analytics' cross-domain linker.
        "_ga", "_gl",
        // Piwik, Matomo's earlier name. Listed one by one rather than as a `pk_` prefix, which is
        // short enough to be someone's own parameter.
        "pk_campaign", "pk_cid", "pk_content", "pk_keyword", "pk_kwd", "pk_medium", "pk_source",
        // AT Internet, now Piano Analytics.
        "at_campaign", "at_medium",
        // Mailchimp.
        "mc_cid", "mc_eid",
        // HubSpot.
        "_hsenc", "_hsmi", "__hsfp", "__hssc", "__hstc", "hsctatracking",
        // Marketo, Oracle Eloqua, Vero, Omeda, Openstat.
        "mkt_tok", "elqtrackid", "elqtrack", "vero_id", "vero_conv", "oly_anon_id", "oly_enc_id",
        "_openstat",
    ]

    /// The URL without its tracking parameters, or the URL itself when it has none.
    ///
    /// Only the query of an `http` or `https` URL is touched, and only by dropping whole
    /// parameters: the ones that stay keep their order and their encoding byte for byte, so a
    /// signed or otherwise fussy link is not rewritten into a different one. A query left empty is
    /// removed along with its `?`.
    public static func removing(from url: URL) -> URL {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let query = components.percentEncodedQuery, !query.isEmpty
        else { return url }

        let parameters = query.split(separator: "&", omittingEmptySubsequences: false)
        let kept = parameters.filter { !isTracking($0) }
        guard kept.count < parameters.count else { return url }

        components.percentEncodedQuery = kept.isEmpty ? nil : kept.joined(separator: "&")
        return components.url ?? url
    }

    /// Whether one `name=value` pair of a query is a tracker, judged by its name alone.
    private static func isTracking(_ parameter: Substring) -> Bool {
        let rawName = parameter.prefix { $0 != "=" }
        let name = (String(rawName).removingPercentEncoding ?? String(rawName)).lowercased()
        guard !name.isEmpty else { return false }
        return names.contains(name) || prefixes.contains { name.hasPrefix($0) && name.count > $0.count }
    }
}
