import SwiftUI

/// When a chat timeline follows its end: it sticks to the end while a reply streams when the
/// reader is at the end (or just sent a message), lets go as soon as the reader scrolls up, and shows
/// "Scroll to end" only then. Used by the Mac SwiftUI timeline (`TimelineFollower`).
public enum TimelineFollowRule {
    /// Within this distance of the end the reader is "at the end" (same threshold as "Scroll to end").
    public static let threshold: CGFloat = 60
    /// Points under the last row, the padding of the list: a `scrollTo` of that row rests this far from the end.
    public static let rest: CGFloat = 16

    public struct Geometry: Equatable, Sendable {
        public var offset: CGFloat
        public var height: CGFloat
        /// Height of the viewport.
        public var container: CGFloat
        /// Points between the bottom of the viewport and the end of the content.
        public var distance: CGFloat

        public init(offset: CGFloat, height: CGFloat, container: CGFloat) {
            self.offset = offset.rounded()
            self.height = height.rounded()
            self.container = container.rounded()
            // A chat shorter than its window stands at the bottom of it, with a negative offset: it is always
            // at its end, also in the frame where it has grown and the offset has not moved yet.
            distance = height <= container ? 0 : max(0, height - offset - container).rounded()
        }
    }

    /// The follow state after a scroll geometry change, and whether the view must go back to the end.
    /// Only the reader moving up lets go. Growth below (a streamed chunk, a new row) and rows settling
    /// their estimated height (the content shrinks and the offset is clamped) keep following and put
    /// the view back at the end.
    ///
    /// `userScrolling` says whether the reader is scrolling (wheel, trackpad, scroller, momentum). A
    /// move up that the reader did not make (a lazy row measured taller above the view, a `scrollTo`
    /// that lands before the new rows are laid out) does not let go: before, that left a message just
    /// sent under the composer, with "Scroll to end" shown.
    ///
    /// A move that is only the reader's never asks to go back to the end, near the end or not (#30, `TimelineFollower`).
    public static func next(following: Bool, old: Geometry, new: Geometry,
                            userScrolling: Bool = true) -> (follow: Bool, repin: Bool) {
        let atEnd = new.distance <= threshold
        guard following else { return (atEnd, false) }
        let movedUp = new.offset < old.offset - 0.5
        let shrank = new.height < old.height - 0.5
        if movedUp && !shrank && userScrolling { return (atEnd, false) } // the reader scrolled up
        if new.height == old.height && new.container == old.container { return (true, !userScrolling && new.distance > rest) }
        return (true, new.distance > 0.5)
    }

    /// Whether the view is at the end of the chat, which hides "Scroll to end". A chat shorter than its
    /// window has nothing to scroll, so it is always at its end, also in the frame where the content has
    /// grown and the offset has not moved yet. The insets that SwiftUI reports do not count: the empty space above a
    /// short chat is one of them, and it is still the old one in that frame.
    public static func isAtEnd(offset: CGFloat, height: CGFloat, container: CGFloat) -> Bool {
        height <= container || offset + container >= height - threshold
    }

    public static func isAtEnd(_ g: ScrollGeometry) -> Bool {
        isAtEnd(offset: g.contentOffset.y, height: g.contentSize.height, container: g.containerSize.height)
    }
}
