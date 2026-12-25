import CoreGraphics

/// When the next earlier turns of the render window join a chat timeline without a press on "Show earlier turns".
/// Used by the Mac SwiftUI timeline (`TimelineFollower`).
///
/// In a chat of short turns the first rows are less high than `reach`: the view is near its top from the start.
/// So being near the top is not enough. One step is asked for by a move of the reader, and the next one waits
/// until the rows of the first are laid out and the scroll place has followed them. The height grows one pass
/// before the place does: in that pass the view still seems to be at its top, and a rule that looked at the
/// height alone asked four times in a row and threw the reader ten turns up (#30).
public struct TimelineEarlierRule: Equatable, Sendable {
    /// The reader is near the top within this distance.
    public static let reach: CGFloat = 1200

    /// The step on its way: the height of the content when it was asked for, and the highest place since then.
    private struct Step: Equatable, Sendable {
        let height: CGFloat
        var top: CGFloat
    }
    private var step: Step?

    public init() {}

    /// Whether one more step joins after this change. `following`: the timeline follows its end.
    /// Two cases ask for a step: the reader left the end and scrolls up near the top, or the rows do not fill the
    /// view, so there is nothing to scroll.
    public mutating func wantsMore(from old: TimelineFollowRule.Geometry, to new: TimelineFollowRule.Geometry, following: Bool) -> Bool {
        let short = new.container > 0 && new.height > 0 && new.height - new.container <= TimelineFollowRule.threshold
        if var step {
            let grown = new.height - step.height
            let followed = following ? new.distance <= TimelineFollowRule.threshold : new.offset - step.top > grown / 2
            step.top = min(step.top, new.offset)
            self.step = grown > 0.5 && followed ? nil : step
            // The place that follows is no move of the reader. Only a view that is still not full goes on.
            guard self.step == nil, short else { return false }
        }
        let up = !following && new.offset < Self.reach && new.offset < old.offset - 0.5 && new.height == old.height
        guard short || up else { return false }
        step = Step(height: new.height, top: new.offset)
        return true
    }

    /// There are no earlier rows: the next growth is text at the end, not a step.
    mutating func nothingJoins() { step = nil }

    /// The rows of the step on its way have just been laid out and the place has not followed them: what is missing.
    func missing(from old: TimelineFollowRule.Geometry, to new: TimelineFollowRule.Geometry) -> CGFloat {
        guard let step, old.height == step.height, new.height > old.height else { return 0 }
        let grown = new.height - old.height
        return new.offset - old.offset > grown / 2 ? 0 : grown
    }
}
