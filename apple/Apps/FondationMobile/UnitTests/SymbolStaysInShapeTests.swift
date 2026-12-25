import SwiftUI
import XCTest
@testable import FondationKit
@testable import FondationMobile

/// At the largest text size a symbol stays inside the shape or the button that holds it (#21).
@MainActor
final class SymbolStaysInShapeTests: XCTestCase {
    /// Room around the view, so ink that leaves it is seen.
    private let room: CGFloat = 40

    /// The points with ink, from the center of the view.
    private func ink(_ view: some View, _ size: DynamicTypeSize) throws -> [CGPoint] {
        let renderer = ImageRenderer(content: view.padding(room).background(Color.white)
            .environment(\.colorScheme, .light).environment(\.dynamicTypeSize, size))
        renderer.scale = 2
        let image = try XCTUnwrap(renderer.cgImage)
        let (w, h) = (image.width, image.height)
        var pixels = [UInt8](repeating: 255, count: w * h * 4)
        let context = try XCTUnwrap(CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var points: [CGPoint] = []
        for y in 0..<h { for x in 0..<w where pixels[(y * w + x) * 4..<(y * w + x) * 4 + 3].contains(where: { $0 < 245 }) {
            points.append(CGPoint(x: (CGFloat(x) + 0.5 - CGFloat(w) / 2) / 2, y: (CGFloat(y) + 0.5 - CGFloat(h) / 2) / 2))
        } }
        XCTAssertFalse(points.isEmpty)
        return points
    }

    private func checkTile(_ symbol: String, _ style: Font.TextStyle, weight: Font.Weight = .semibold, side: CGFloat, cornerRadius: CGFloat? = nil,
                           line: UInt = #line) throws {
        try checkShape(DataSymbolTile(symbol, hue: .accent, style: style, weight: weight, side: side, cornerRadius: cornerRadius),
                       "\(symbol), \(style)", side: side, circle: cornerRadius == nil, line: line)
    }

    private func checkShape(_ tile: some View, _ name: String, side: CGFloat, circle: Bool, slack: CGFloat = 0.75, line: UInt = #line) throws {
        for size in [DynamicTypeSize.large, .accessibility5] {
            let reach = try ink(tile, size).map { circle ? hypot($0.x, $0.y) : max(abs($0.x), abs($0.y)) }.max() ?? 0
            XCTAssertLessThanOrEqual(reach, side / 2 + slack, "\(name) in \(side) pt, \(size)", line: line)
        }
    }

    func testTheSymbolsOfHealthStayInTheirShape() throws {
        for metric in HealthMetric.allCases {
            try checkTile(metric.symbol, .title2, side: 56)
            try checkTile(metric.symbol, .title3, side: 40, cornerRadius: 10)
            try checkTile(metric.symbol, .subheadline, side: 30, cornerRadius: 8)
            try checkTile(metric.symbol, .footnote, side: 30, cornerRadius: 8)
        }
        for prompt in HealthPrompt.all { try checkShape(HealthPromptCard.symbol(prompt), prompt.symbol, side: 36, circle: true) }
        for symbol in HealthOptInView.promiseList.map(\.symbol) { try checkTile(symbol, .subheadline, side: 36) }
    }

    func testTheSymbolsOfEmptyPagesStayInTheirCircle() throws {
        for symbol in ["chart.bar.xaxis", "heart.text.square", "heart.text.square.fill"] { try checkTile(symbol, .title2, side: 56) }
    }

    func testThePlusOfANewBotStaysInItsCircle() throws {
        try checkTile("plus", .title3, weight: .medium, side: 40)
    }

    func testTheNumberOfAStepStaysInItsCircle() throws {
        for (number, state) in [(1, BotChannelGuideStep.State.todo), (3, .todo), (2, .needsAction), (1, .done)] {
            let step = BotChannelGuideStep(kind: .createBot, number: number, title: "", detail: nil, state: state)
            // Without a word the row is its mark, at the top left. The line of its circle is 1.5 pt wide.
            try checkShape(BotChannelStepRow(step).frame(width: 24, height: 24, alignment: .topLeading), "step \(number), \(state)",
                           side: 24, circle: true, slack: 1)
        }
    }

    private func checkButton(_ symbol: String, width: CGFloat, line: UInt = #line) throws {
        let button = MobileButtonSymbol(name: symbol, width: width)
        let box = UIHostingController(rootView: button).sizeThatFits(in: CGSize(width: 300, height: 300))
        XCTAssertGreaterThanOrEqual(min(box.width, box.height), 44, "the touch area of \(symbol)", line: line)
        let points = try ink(button, .accessibility5)
        XCTAssertLessThanOrEqual(points.map { abs($0.x) }.max() ?? 0, width / 2, "\(symbol) in \(width) pt", line: line)
        XCTAssertLessThanOrEqual(points.map { abs($0.y) }.max() ?? 0, 22, "\(symbol), height", line: line)
    }

    func testTheButtonsOfTheTerminalHoldTheirSymbol() throws {
        for symbol in ["doc.on.doc", "checkmark", "doc.on.clipboard", "keyboard.chevron.compact.down"] { try checkButton(symbol, width: 44) }
    }

    func testTheOrderButtonOfAMicrophoneHoldsItsSymbol() throws {
        try checkButton("line.3.horizontal", width: 48)
    }

    /// The limit starts from the size of the system style, so nothing changes at the usual text size.
    func testTheUsualSizeIsTheOneOfTheSystem() {
        let usual = UITraitCollection(preferredContentSizeCategory: .large)
        let styles: [(Font.TextStyle, UIFont.TextStyle)] = [
            (.largeTitle, .largeTitle), (.title, .title1), (.title2, .title2), (.title3, .title3), (.headline, .headline), (.body, .body),
            (.callout, .callout), (.subheadline, .subheadline), (.footnote, .footnote), (.caption, .caption1), (.caption2, .caption2),
        ]
        for (style, native) in styles {
            XCTAssertEqual(TextGrowth.iosSize(style), UIFont.preferredFont(forTextStyle: native, compatibleWith: usual).pointSize, "\(style)")
        }
    }
}
