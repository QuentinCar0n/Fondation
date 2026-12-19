import SwiftUI
import Testing
@testable import FondationKit

/// `NoticeStackLimit` counts resolved subviews: a banner view that renders nothing must not
/// count, or the "+N more" chip would promise banners that are not there.
@Suite("Notice stack limit")
@MainActor
struct NoticeStackLimitTests {
    final class Box { var counts: [Int] = [] }

    struct Maybe: View {
        let show: Bool
        var body: some View { if show { Text("banner") } }
    }

    struct Probe<Content: View>: View {
        let box: Box
        @ViewBuilder let content: Content
        var body: some View {
            Group(subviews: content) { subviews in
                let _ = box.counts.append(subviews.count)
                VStack { ForEach(subviews) { $0 } }
            }
        }
    }

    @Test func emptyCustomViewsDoNotCount() {
        let box = Box()
        let view = Probe(box: box) {
            Maybe(show: false)
            Maybe(show: true)
            Maybe(show: false).noticeStackPriority(2)
            if false { Text("never") }
            Text("always")
        }
        let r = ImageRenderer(content: view.frame(width: 200, height: 200))
        _ = r.cgImage
        #expect(box.counts.last == 2)
    }
}
