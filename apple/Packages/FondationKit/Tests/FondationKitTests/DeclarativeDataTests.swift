import SwiftUI
import Testing
@testable import FondationKit

struct DeclarativeDataTests {
    private func tab(_ id: String) -> UINodeTab { UINodeTab(id: id, title: id, child: .unknown) }

    @Test func chosenTabStaysUntilItIsGone() {
        let tabs = [tab("cpu"), tab("disk")]
        #expect(DeclarativeTabChoice.resolve("disk", in: tabs) == "disk")
        #expect(DeclarativeTabChoice.resolve(nil, in: tabs) == "cpu")
        #expect(DeclarativeTabChoice.resolve("sensors", in: tabs) == "cpu")
        #expect(DeclarativeTabChoice.resolve("cpu", in: []) == nil)
    }

    @Test func barsStackAndNeverLeaveTheScale() {
        #expect(BarsLayout.stack([0.25, 0.5], max: 1) == [0...0.25, 0.25...0.75])
        #expect(BarsLayout.stack([3, 3], max: 4) == [0...0.75, 0.75...1])
        #expect(BarsLayout.stack([-1, .nan, 0.5], max: 1) == [0...0, 0...0, 0...0.5])
        #expect(BarsLayout.stack([1], max: 0) == [0...0])
        #expect(BarsLayout.stack([], max: 1).isEmpty)
    }

    @Test func scaleFallsBackToTheHighestBar() {
        #expect(BarsLayout.top(UINodeBars(series: [], bars: [[1, 2], [], [4, -9]])) == 4)
        #expect(BarsLayout.top(UINodeBars(series: [], bars: [[1]], max: 10)) == 10)
        #expect(BarsLayout.top(UINodeBars(series: [], bars: [])) == 0)
    }

    #if os(macOS)
    /// More tab names than the width: the row scrolls, the page keeps its width.
    @MainActor @Test func wideTabsNeverWidenThePage() {
        let tabs = ["Processor", "Memory", "Disk", "Network", "Sensors"].map { UINodeTab(id: $0, title: $0, child: .text("x", style: nil)) }
        for width in [150.0, 900.0] {
            let page = VStack { DeclarativeTabs(tabs: tabs) { _ in Text("x") } }.frame(maxWidth: 640).frame(maxWidth: .infinity)
            let size = NSHostingController(rootView: page).sizeThatFits(in: CGSize(width: width, height: 2000))
            #expect(size.width <= width, "\(size.width) in \(width)")
        }
    }
    #endif
}
