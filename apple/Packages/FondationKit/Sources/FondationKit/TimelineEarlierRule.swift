import CoreGraphics

/// When the next earlier turns of the render window join a chat timeline without a press on "Show earlier turns":
/// one step each time the view comes within `reach` of its top. Used by the Mac SwiftUI timeline (`TimelineFollower`).
/// In a chat of short turns the view is near its top from the start, so there the button stays.
public enum TimelineEarlierRule {
    public static let reach: CGFloat = 1200

    public static func wantsMore(from old: TimelineFollowRule.Geometry, to new: TimelineFollowRule.Geometry) -> Bool {
        old.offset >= reach && new.offset < reach
    }
}
