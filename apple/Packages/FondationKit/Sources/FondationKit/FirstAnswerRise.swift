import SwiftUI
#if os(macOS)
import AppKit
#endif

/// The first message of a new chat on its way (#26). It leaves from the upper edge of the home's composer and goes down with
/// it, on the same curve. Then the page of the host takes its place: the rows of a short chat stand at the end of the window, so
/// they went up by the height of the answer in one frame. Now they rise there in one movement. A page that comes while the
/// message still goes down bends its way to the new place.
///
/// Only a chat whose first row is a message not yet at the host is held, and only until shortly after its page is there. A chat
/// that opens, streams or loads earlier turns is never held, and the first scroll of the reader ends it at once. It draws only:
/// the scroll offset, the size of the content and the follow rule (`TimelineFollower`) know nothing of it.
/// Reduce Motion: no movement, the rows are at their place at once.
struct FirstAnswerRise: ViewModifier {
    let firstRow: String?
    @State private var held: Bool
    /// Upper edge of the rows as it is drawn, in the window: the scroll view counts the empty space above a short chat as its
    /// own margin and always says 0.
    @State private var top: CGFloat?
    @State private var height: CGFloat = 0
    @State private var moves = false
    /// The first row of the host's page. Another one after it: earlier turns joined above.
    @State private var answered: String?
    /// The composer that the message leaves from. Nil: it has left, or it does not move.
    @State private var from: CGRect?
    /// Upper edge of the rows at rest.
    @State private var rest: CGFloat?
    /// While the message leaves: the lowest place of the rows that keeps it above the composer. The space for the composer can
    /// come in late, and without it the rows stand too low: the message went behind the composer.
    @State private var lowest: CGFloat?
    /// The least that a chat keeps free under its last row, next to the height of the composer.
    private static let underLastRow: CGFloat = 56
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct Rows: Equatable { let top: CGFloat, height: CGFloat, short: Bool }

    init(firstRow: String?) {
        self.firstRow = firstRow
        _held = State(initialValue: Self.waits(firstRow))
        _from = State(initialValue: FirstMessageFlight.shared.departure(firstRow))
    }

    private static func waits(_ row: String?) -> Bool { row?.hasPrefix("local_") == true }

    func body(content: Content) -> some View {
        let still = reduceMotion || FMotion.reduced, waits = Self.waits(firstRow)
        let holds = held && !still && (waits || answered == nil || answered == firstRow)
        content
            // Only the place that is drawn has the curve. `withAnimation` also reached the scroll view, which then slid by itself.
            .animation(moves ? FMotion.travel : nil) { $0.modifier(HeldTop(top: top ?? 0, holds: holds && top != nil)) }
            .onGeometryChange(for: Rows?.self) { holds ? Rows(top: $0.frame(in: .global).minY, height: $0.size.height, short: $0.isShortChat) : nil } action: { rows in
                guard let rows else { return }
                guard rows.short else { return end() }
                height = rows.height
                // The space for the composer comes in while the message still waits: that is no movement.
                if !moves { moves = !waits && top != nil }
                rest = rows.top
                if from == nil { top = min(rows.top, lowest ?? .infinity) }
            }
            .opacity(from != nil && holds ? 0 : 1) // until its start is known, a frame at most
            .task { if holds { await leave() } }
            .onChange(of: firstRow) { if holds, !waits { answered = firstRow } else if !holds { end() } }
            .task(id: waits) {
                guard held else { return }
                try? await Task.sleep(for: .seconds(waits ? 5 : 1.2))
                if !Task.isCancelled { end() }
            }
        #if os(macOS)
            .onReceive(NotificationCenter.default.publisher(for: NSScrollView.willStartLiveScrollNotification)) { scrolled($0.object) }
            .onReceive(NotificationCenter.default.publisher(for: NSScrollView.didLiveScrollNotification)) { scrolled($0.object) }
        #endif
    }

    #if os(macOS)
    /// Every scroll view of the app tells of its scrolls: the one with the height of these rows is theirs.
    private func scrolled(_ view: Any?) {
        guard held, let rows = (view as? NSScrollView)?.documentView, abs(rows.frame.height - height) < 2 else { return }
        end()
    }
    #endif

    /// The start needs the place of the message at rest, which the first layout gives.
    private func leave() async {
        guard let composer = from else { return }
        let flight = FirstMessageFlight.shared
        for _ in 0..<6 where flight.place == nil || rest == nil { try? await Task.sleep(for: .milliseconds(8)) }
        flight.left(firstRow)
        guard held, let message = flight.place, let start = rest else { return from = nil }
        // Its lower edge on the upper edge of the composer.
        top = start + composer.minY - message.maxY
        lowest = 2 * start + height - composer.height - Self.underLastRow - message.maxY
        await Task.yield()
        guard held else { return }
        moves = true
        from = nil
        top = min(rest ?? start, lowest ?? .infinity)
        try? await Task.sleep(for: .milliseconds(400))
        guard held else { return }
        lowest = nil
        top = rest
        try? await Task.sleep(for: .milliseconds(400))
        // At rest and still not at the host: the message follows the space for the composer again, without a curve of its own.
        if held, answered == nil { moves = false }
    }

    private func end() {
        guard held else { return }
        held = false
        from = nil
        moves = false
        top = nil
    }
}

/// Draws the rows with their upper edge at `top`, wherever the scroll view puts them in the same frame.
private struct HeldTop: ViewModifier, @preconcurrency Animatable {
    var top: CGFloat
    let holds: Bool
    var animatableData: CGFloat {
        get { top }
        set { top = newValue }
    }

    func body(content: Content) -> some View {
        let top = top, holds = holds
        // `top` is what moves. The distance itself must follow each frame, without a curve of its own.
        content.animation(nil) { rows in
            rows.visualEffect { rows, place in rows.offset(y: holds && place.isShortChat ? top - place.frame(in: .global).minY : 0) }
        }
    }
}

private extension GeometryProxy {
    /// Taller than its window, the chat scrolls: a row that left the window is not built any more, so it cannot be drawn on its way.
    var isShortChat: Bool { bounds(of: .scrollView(axis: .vertical)).map { size.height <= $0.height + 1 } ?? false }
}

extension View {
    /// On the rows of a chat, inside its scroll view. `firstRow`: the id of the first one.
    public func risesWithFirstAnswer(firstRow: String?) -> some View { modifier(FirstAnswerRise(firstRow: firstRow)) }
}
