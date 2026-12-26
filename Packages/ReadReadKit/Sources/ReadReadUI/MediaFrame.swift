import SwiftUI

/// Gives a picture the whole width on offer and exactly the height its own shape needs there, so
/// nothing of it is cropped. Without a shape it is a tile of a fixed height.
///
/// A `Layout` rather than `aspectRatio(_:contentMode: .fit)`, because that modifier fits the
/// proposed *height* as well. A timeline row is drawn at a height measured beforehand and rounded,
/// and a stack divides what height it has among its children, so a picture that listened to either
/// would come out narrower than the row. Only the width decides here.
///
/// The shape comes from the attachment's stored dimensions, never from the downloaded picture. A
/// row therefore has its final height before anything has loaded, and does not move while scrolled.
struct MediaFrame: Layout {

    /// Width over height, or `nil` when the server did not say or the shape should not count.
    /// See ``MediaAspect``.
    let aspectRatio: CGFloat?

    /// How tall to be without an aspect ratio.
    let fallbackHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        size(forWidth: proposal.width)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for subview in subviews {
            subview.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
        }
    }

    /// The size taken when offered a width.
    ///
    /// `nil` and infinity are questions about an ideal or a maximum rather than real widths, and
    /// are answered with the width the fallback height would give.
    func size(forWidth proposed: CGFloat?) -> CGSize {
        guard let proposed, proposed.isFinite else {
            return CGSize(width: fallbackHeight * (aspectRatio ?? 1), height: fallbackHeight)
        }
        let width = max(0, proposed)
        guard let aspectRatio, aspectRatio > 0 else {
            return CGSize(width: width, height: fallbackHeight)
        }
        return CGSize(width: width, height: width / aspectRatio)
    }
}
