#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import FondationKit

/// A reader who scrolled up keeps the same words at the same place (#8), in a real scroll view.
@MainActor @Suite(.serialized) struct TimelineReaderPositionTests {
    @MainActor @Observable final class Chat {
        var redraws = 0
        var first = 40
        var thread = "a"
        var marked: CGFloat = 0
    }

    struct Page: View {
        let chat: Chat
        var body: some View {
            let redraws = chat.redraws
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    ForEach((chat.first..<100).map { "row \($0)" }, id: \.self) { row in
                        Text(verbatim: "\(row), \(redraws)").frame(height: 58)
                            .background(GeometryReader { g in
                                Color.clear.onChange(of: g.frame(in: .global).minY, initial: true) { _, y in
                                    if row == "row 92" { chat.marked = y }
                                }
                            })
                    }
                    Color.clear.frame(height: redraws > 0 ? 150 : 110) // the room of the composer and its notices
                }
                .scrollTargetLayout()
            }
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(.bottom, for: .alignment)
            .defaultScrollAnchor(.top, for: .sizeChanges)
            .id(chat.thread)
            .keepsReaderPosition(threadId: chat.thread)
            .frame(width: 500, height: 600)
        }
    }

    private static func scrollView(in view: NSView) -> NSScrollView? {
        if let found = view as? NSScrollView { return found }
        return view.subviews.lazy.compactMap { scrollView(in: $0) }.first
    }

    private static func distanceToEnd(_ scroll: NSScrollView) -> CGFloat {
        (scroll.documentView?.frame.height ?? 0) - scroll.contentView.bounds.maxY
    }

    /// Waits until the page stands still: ten readings in a row are the same.
    private static func still(_ read: () -> CGFloat) async throws {
        var last = read(), same = 0
        for _ in 0..<200 where same < 10 {
            try await Task.sleep(for: .milliseconds(25))
            let now = read()
            same = abs(now - last) < 0.5 ? same + 1 : 0
            last = now
        }
    }

    @Test func aRedrawAndRowsAboveMoveNothing() async throws {
        let chat = Chat()
        let window = NSWindow(contentRect: NSRect(x: -3000, y: 100, width: 500, height: 600),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: Page(chat: chat))
        window.contentView = host
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        try await Self.still { chat.marked }
        let scroll = try #require(Self.scrollView(in: host))
        try #require(Self.distanceToEnd(scroll) < 2) // it opens at its end

        // The reader scrolls up, to the middle of a row.
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        for _ in 0..<16 {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: scroll.contentView.bounds.origin.y - 20))
            scroll.reflectScrolledClipView(scroll.contentView)
            NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
            try await Task.sleep(for: .milliseconds(16))
        }
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        try await Self.still { chat.marked }
        let place = chat.marked
        try #require(Self.distanceToEnd(scroll) > 200)

        chat.redraws += 1
        try await Self.still { chat.marked }
        #expect(abs(chat.marked - place) < 1, "a redraw moved the text by \(chat.marked - place) pt")

        chat.first = 20
        try await Self.still { chat.marked }
        #expect(abs(chat.marked - place) < 1, "earlier rows moved the text by \(chat.marked - place) pt")

        for thread in ["b", "a"] {
            chat.thread = thread
            try await Self.still { Self.scrollView(in: host).map(Self.distanceToEnd) ?? -1 }
            let shown = try #require(Self.scrollView(in: host))
            #expect(Self.distanceToEnd(shown) < 2, "chat \(thread) opens at its end")
        }
    }
}
#endif
