import SwiftUI

/// Keeps what the reader looks at in place while rows above it change: earlier turns that join the
/// timeline, a lazy row measured at another height than its estimate, an image or code block above that
/// settles its size. The scroll position is the top visible row (`scrollTargetLayout` on the stack).
///
/// The row is state of this modifier. A new top row then redraws the modifier alone, not the page around
/// it. SwiftUI must read back the row that it wrote itself: kept outside of the view, the row was new to
/// SwiftUI at the next redraw of the page, which scrolled to it, so the text of a reader who had scrolled
/// up moved to the top of its row (a cut of the connection was enough, #8).
struct TimelineReaderPosition: ViewModifier {
    let threadId: String?
    @State private var top: Top?

    struct Top: Equatable {
        let threadId: String?
        let row: String
    }

    func body(content: Content) -> some View {
        content.scrollPosition(id: Binding(
            // The row of another chat is no target: a chat opens at its end.
            get: { top?.threadId == threadId ? top?.row : nil },
            set: { row in top = row.map { Top(threadId: threadId, row: $0) } }
        ), anchor: .top)
        .onChange(of: threadId) { top = nil } // a chat opened again starts at its end, not at an old row
    }
}

public extension View {
    /// See `TimelineReaderPosition`. `threadId`: the chat that the scroll view shows.
    func keepsReaderPosition(threadId: String?) -> some View {
        modifier(TimelineReaderPosition(threadId: threadId))
    }
}
