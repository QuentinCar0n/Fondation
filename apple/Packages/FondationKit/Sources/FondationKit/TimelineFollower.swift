import SwiftUI
#if os(macOS)
import AppKit
#endif

/// Keeps a chat timeline at its end while the reader stays there, and leaves it alone as soon as the reader
/// scrolls up (rule: `TimelineFollowRule`). Also says when earlier turns join (`TimelineEarlierRule`).
/// Used by the Mac SwiftUI timeline through `followsTimelineEnd`.
///
/// A `scrollTo` during a gesture of the reader does two things in SwiftUI: the view jumps back to that place a
/// few events later, and the scroll phase becomes idle although the same gesture goes on. The rule then read each
/// next event as a move that nobody made, and pulled the view back to the end every time: a reader who had come
/// back to the end could not scroll up again with a mouse wheel (#30). So nothing is asked for a move that is
/// only the reader's, growth during a gesture moves the scroll view itself, and the gesture is known from the
/// scroll view, not only from the phase.
@MainActor public final class TimelineFollower {
    /// What the view does after a change.
    enum Step: Equatable { case none, scrollTo, move }

    public private(set) var following = true
    var phaseScrolls = false
    private(set) var geometry = TimelineFollowRule.Geometry(offset: 0, height: 0, container: 0)
    private var earlier = TimelineEarlierRule()
    /// The reader moved up in this gesture and is still within the threshold: growth waits for the end of it.
    private var leaving = false
    private var owed = false
    /// A jump to a row (minimap, find) is on its way until then: its moves are wanted, also while rows on the way
    /// take their real height. A jump to a row that is already on screen moves nothing, so the time ends it.
    private var jumpEnds: ContinuousClock.Instant?
    #if os(macOS)
    private weak var live: NSScrollView?
    var readerScrolls: Bool { phaseScrolls || live != nil }
    #else
    var readerScrolls: Bool { phaseScrolls }
    #endif

    public init() {}

    /// A message was sent, or a jump to the end: follow again.
    public func follow() {
        following = true
        jumpEnds = nil
        leaving = false
        owed = false
    }

    /// Another chat: its own rows, its own gestures.
    public func reset() {
        follow()
        earlier = TimelineEarlierRule()
        #if os(macOS)
        live = nil
        #endif
    }

    /// Before a jump to a row by code. Without it the jump is a move that nobody made, and the view goes back to the end.
    public func jump() { jumpEnds = .now + .milliseconds(700) }

    func changed(from old: TimelineFollowRule.Geometry, to new: TimelineFollowRule.Geometry) -> Step {
        geometry = new
        let reader = readerScrolls
        let jumping = jumpEnds.map { $0 > .now } ?? false
        let step = TimelineFollowRule.next(following: following, old: old, new: new, userScrolling: reader || jumping)
        if reader, new.offset < old.offset - 0.5 { leaving = true }
        if new.offset > old.offset + 0.5 { leaving = false }
        following = step.follow
        if !following { leaving = false; owed = false; jumpEnds = nil }
        guard step.repin, !jumping else { return .none }
        if reader, leaving { owed = true; return .none }
        return reader ? .move : .scrollTo
    }

    /// The gesture is over: true when the view goes to the end, for text that came while the reader moved up a little.
    func gestureEnded() -> Bool {
        guard !readerScrolls else { return false }
        defer { leaving = false; owed = false }
        return following && owed
    }

    func wantsEarlier() -> Bool { earlier.wantsMore(geometry, following: following) }

    #if os(macOS)
    /// `scroll` tells of a gesture. Every scroll view of the app does: the one with the size of the timeline is it.
    func gesture(in scroll: NSScrollView?, on: Bool) {
        guard let scroll else { return }
        if !on { if live === scroll { live = nil }; return }
        guard live !== scroll, let document = scroll.documentView,
              abs(document.frame.height - geometry.height) < 2, abs(scroll.contentView.bounds.height - geometry.container) < 2 else { return }
        live = scroll
    }

    /// The end, without a `scrollTo`: down only, by what is missing.
    func moveToEnd() {
        let missing = geometry.height - geometry.container - TimelineFollowRule.rest - geometry.offset
        guard let live, missing > 0.5 else { return }
        live.contentView.scroll(to: NSPoint(x: live.contentView.bounds.minX, y: live.contentView.bounds.minY + missing))
        live.reflectScrolledClipView(live.contentView)
    }
    #endif
}

private struct TimelineFollowsEnd: ViewModifier {
    let follower: TimelineFollower
    let threadId: String?
    let scrollToEnd: () -> Void
    let left: () -> Void
    let earlier: () -> Void

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: TimelineFollowRule.Geometry.self) {
                .init(offset: $0.contentOffset.y, height: $0.contentSize.height,
                      insets: $0.contentInsets.top + $0.contentInsets.bottom, container: $0.containerSize.height)
            } action: { old, new in
                let followed = follower.following
                let step = follower.changed(from: old, to: new)
                if followed, !follower.following { left() }
                switch step {
                case .none: break
                case .scrollTo: scrollToEnd()
                case .move:
                    #if os(macOS)
                    follower.moveToEnd()
                    #else
                    scrollToEnd()
                    #endif
                }
                if follower.wantsEarlier() { earlier() }
            }
            .onScrollPhaseChange { _, phase in
                // The reader moves the timeline (wheel, trackpad, scroller, momentum), not a `scrollTo` or a layout pass.
                follower.phaseScrolls = phase == .interacting || phase == .decelerating || phase == .tracking
                if follower.gestureEnded() { scrollToEnd() }
            }
            .onChange(of: threadId) { follower.reset() }
        #if os(macOS)
            .onReceive(NotificationCenter.default.publisher(for: NSScrollView.willStartLiveScrollNotification)) {
                follower.gesture(in: $0.object as? NSScrollView, on: true)
            }
            .onReceive(NotificationCenter.default.publisher(for: NSScrollView.didLiveScrollNotification)) {
                follower.gesture(in: $0.object as? NSScrollView, on: true)
            }
            .onReceive(NotificationCenter.default.publisher(for: NSScrollView.didEndLiveScrollNotification)) {
                follower.gesture(in: $0.object as? NSScrollView, on: false)
                if follower.gestureEnded() { scrollToEnd() }
            }
        #endif
    }
}

public extension View {
    /// See `TimelineFollower`. `scrollToEnd`: a `scrollTo` of the last row. `left`: the reader left the end.
    /// `earlier`: one more step of earlier turns joins the list.
    func followsTimelineEnd(_ follower: TimelineFollower, threadId: String?, scrollToEnd: @escaping () -> Void,
                            left: @escaping () -> Void = {}, earlier: @escaping () -> Void = {}) -> some View {
        modifier(TimelineFollowsEnd(follower: follower, threadId: threadId, scrollToEnd: scrollToEnd, left: left, earlier: earlier))
    }
}
