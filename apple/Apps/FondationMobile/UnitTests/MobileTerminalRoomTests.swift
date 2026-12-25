import SwiftUI
import XCTest
@testable import FondationKit
@testable import FondationMobile

/// The rows and columns asked for a terminal fill its room on the screen and stay in it, at each text size (#21).
@MainActor
final class MobileTerminalRoomTests: XCTestCase {
    @Observable final class Shown {
        var grid = TerminalGrid(cols: 1, rows: 1)
        var fontSize = MobileTerminalPrefs.defaultSize
        var mono: String?
    }

    /// The page of the terminal: as many lines as were asked for, each as long as was asked for.
    private struct Page: View {
        let shown: Shown

        var body: some View {
            MobileTerminalRoom(fontSize: shown.fontSize, onFit: { shown.grid = $0 }) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(0..<Int(shown.grid.rows), id: \.self) { _ in line(Int(shown.grid.cols)) }
                        Color.clear.frame(height: MobileTerminalMetrics.mark)
                    }
                    .padding(.horizontal, MobileTerminalMetrics.sides).padding(.vertical, MobileTerminalMetrics.ends)
                }
                .defaultScrollAnchor(.bottom)
            }
            .environment(\.markdownTextStyle, MarkdownTextStyle(monoName: shown.mono))
            .navigationTitle("Terminal").navigationBarTitleDisplayMode(.inline)
        }

        private func line(_ count: Int) -> some View {
            MobileTerminalLine(text: AttributedString(String(repeating: "M", count: count)), fontSize: shown.fontSize)
        }
    }

    private let shown = Shown()
    private var window: UIWindow!

    override func setUp() async throws {
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = UINavigationController(rootViewController: UIHostingController(rootView: Page(shown: shown)))
        window.isHidden = false
    }

    override func tearDown() async throws { window.isHidden = true }

    private func scroll(_ view: UIView) -> UIScrollView? {
        (view as? UIScrollView) ?? view.subviews.lazy.compactMap { self.scroll($0) }.first
    }

    private func check(_ size: UIContentSizeCategory, _ name: String, line: UInt = #line) throws {
        window.traitOverrides.preferredContentSizeCategory = size
        for _ in 0..<12 {
            window.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        let page = try XCTUnwrap(scroll(window), line: line)
        let room = page.bounds.height - page.adjustedContentInset.top - page.adjustedContentInset.bottom
        let drawn = UIHostingController(rootView: MobileTerminalLine(text: AttributedString(String(repeating: "M", count: Int(shown.grid.cols))), fontSize: shown.fontSize)
            .environment(\.markdownTextStyle, MarkdownTextStyle(monoName: shown.mono))
            .environment(\.dynamicTypeSize, DynamicTypeSize(size) ?? .large)).sizeThatFits(in: CGSize(width: 5000, height: 5000))
        XCTAssertGreaterThan(drawn.height, 0, line: line)
        XCTAssertGreaterThan(page.adjustedContentInset.top, 0, "the bar at the top is there", line: line)
        XCTAssertLessThanOrEqual(page.contentSize.height, room + 0.5, "\(name): \(shown.grid.rows) rows are in the room below the bar", line: line)
        XCTAssertGreaterThan(page.contentSize.height + drawn.height, room, "\(name): \(shown.grid.rows) rows fill the room", line: line)
        // The sides that the page leaves free: the rail of iPhone Duo, the camera of a turned iPhone.
        let sides = try XCTUnwrap((window.rootViewController as? UINavigationController)?.topViewController?.view, line: line).safeAreaInsets
        let width = window.bounds.width - sides.left - sides.right - 2 * MobileTerminalMetrics.sides
        XCTAssertLessThanOrEqual(drawn.width, width + 0.5, "\(name): \(shown.grid.cols) columns are on the screen", line: line)
        XCTAssertGreaterThan(drawn.width / CGFloat(shown.grid.cols) * CGFloat(shown.grid.cols + 1), width, "\(name): \(shown.grid.cols) columns fill the width, sides \(sides.left) and \(sides.right)", line: line)
    }

    func testTheGridFollowsTheTextSizeOfAnOpenTerminal() throws {
        try check(.large, "usual")
        let usual = shown.grid
        try check(.accessibilityExtraExtraExtraLarge, "largest")
        XCTAssertLessThan(shown.grid.rows, usual.rows)
        XCTAssertLessThan(shown.grid.cols, usual.cols)
        try check(.extraSmall, "smallest")
        try check(.large, "usual again")
        XCTAssertEqual(shown.grid, usual)
    }

    func testTheGridFollowsTheRotation() throws {
        for size in [UIContentSizeCategory.large, .accessibilityExtraExtraExtraLarge] {
            window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
            try check(size, "upright \(size.rawValue)")
            let upright = shown.grid
            window.frame = CGRect(x: 0, y: 0, width: 874, height: 402)
            try check(size, "on its side \(size.rawValue)")
            XCTAssertGreaterThan(shown.grid.cols, upright.cols)
            XCTAssertLessThan(shown.grid.rows, upright.rows)
        }
    }

    func testTheGridFollowsTheSizeAndTheFontOfTheTerminal() throws {
        for size in [MobileTerminalPrefs.minSize, MobileTerminalPrefs.maxSize] {
            shown.fontSize = size
            try check(.large, "\(size) points")
        }
        shown.mono = "Courier New"
        try check(.large, "another font")
        try check(.accessibilityExtraExtraExtraLarge, "another font, largest")
    }

    /// A size that is not known yet asks for nothing, and a tiny room keeps a grid that a shell can use.
    func testNoGridWithoutARoom() {
        XCTAssertNil(MobileTerminalMetrics.grid(room: CGSize(width: 402, height: 700), cell: .zero))
        XCTAssertNil(MobileTerminalMetrics.grid(room: .zero, cell: CGSize(width: 6, height: 13)))
        XCTAssertEqual(MobileTerminalMetrics.grid(room: CGSize(width: 60, height: 50), cell: CGSize(width: 20, height: 36)), TerminalGrid(cols: 10, rows: 4))
    }
}
