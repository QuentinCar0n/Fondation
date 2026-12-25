import CoreGraphics

/// When the next earlier turns of the render window join a chat timeline without a press on "Show earlier turns".
/// Used by the Mac SwiftUI timeline (`TimelineFollower`).
///
/// Before, one step came each time the view came within `reach` of its top. In a chat of short turns the first
/// rows are less than that high: the view was near its top from the start, never came near it again, and the
/// reader stopped at the button.
public struct TimelineEarlierRule: Equatable, Sendable {
    /// The reader is near the top within this distance.
    public static let reach: CGFloat = 1200

    /// Height of the content when the last step was asked for. The rows of that step are not in the list as long
    /// as the content is not taller: another step now would be the start of loading the whole chat.
    private var askedAt: CGFloat?

    public init() {}

    /// Whether one more step joins after this change. `following`: the timeline follows its end.
    /// Two cases ask for a step: the reader left the end and is near the top, or the rows do not fill the view,
    /// so there is nothing to scroll.
    public mutating func wantsMore(_ g: TimelineFollowRule.Geometry, following: Bool) -> Bool {
        if g.offset >= Self.reach { askedAt = nil }
        if let askedAt, g.height <= askedAt + 0.5 { return false }
        let short = g.container > 0 && g.height > 0 && g.height - g.container <= TimelineFollowRule.threshold
        guard short || (!following && g.offset < Self.reach) else { return false }
        askedAt = g.height
        return true
    }
}
