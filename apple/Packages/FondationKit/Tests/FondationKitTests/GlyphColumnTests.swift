#if os(macOS)
import SwiftUI
import Testing
@testable import FondationKit

/// The state symbol of a row keeps its distance from the words beside it when the text grows (#12): at the
/// largest text the symbol of a sub-agent that failed touched the title of its card.
@MainActor @Suite struct GlyphColumnTests {
    /// Points without ink between the symbol, the first thing drawn from the left, and the words.
    private func gap(_ row: some View, textSize: CGFloat) throws -> CGFloat {
        var fonts = AppFonts()
        fonts.textSize = textSize
        let renderer = ImageRenderer(content: row.frame(width: 420, alignment: .leading).padding(8).background(Color.white)
            .environment(\.colorScheme, .light).environment(\.appFonts, fonts))
        renderer.scale = 2
        let image = try #require(renderer.cgImage)
        let (w, h) = (image.width, image.height)
        var pixels = [UInt8](repeating: 255, count: w * h * 4)
        let context = try #require(CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        // Green: the red symbols are dark in it, the pale fill of a card is not.
        let inked = (0..<w).map { x in (0..<h).contains { pixels[($0 * w + x) * 4 + 1] < 215 } }
        let symbol = try #require(inked.firstIndex(of: true))
        let end = try #require(inked[symbol...].firstIndex(of: false))
        let words = try #require(inked[end...].firstIndex(of: true))
        return CGFloat(words - end) / 2
    }

    private func check(_ name: String, _ row: some View) throws {
        let usual = try gap(row, textSize: 16), largest = try gap(row, textSize: 24)
        #expect(usual >= 6, "\(name): \(usual) pt at the usual text")
        #expect(largest >= usual - 0.5, "\(name): \(largest) pt at the largest text, \(usual) at the usual one")
    }

    @Test(arguments: [AgentRunState.failed, .stopped, .queued, .paused])
    func theRowOfASubagentKeepsTheGap(_ state: AgentRunState) throws {
        try check("\(state)", AgentRunRow(title: "Check the links", state: state))
    }

    @Test(arguments: ["failed", "cancelled", "completed"])
    func theResultOfASubagentKeepsTheGap(_ outcome: String) throws {
        let item = SubagentCardTests.item(["type": "subagent_report", "title": "Check the links", "outcome": outcome])
        try check(outcome, SubagentReportCard(item: item) { _ in })
    }

    @Test func theSummaryStartsUnderTheTitle() throws {
        // Same column for both lines: the ink of the summary fills no part of the gap.
        let item = SubagentCardTests.item(["type": "subagent_report", "title": "Check the links", "outcome": "failed", "summary": "Hello, two links are broken"])
        try check("summary", SubagentReportCard(item: item) { _ in })
    }

    @Test func theRowsOutsideTheChatKeepTheGap() throws {
        try check("health sync", HealthSyncFlow(platform: .mac))
        for metric in HealthMetric.allCases { try check("\(metric)", HealthMetricLabel(metric: metric)) }
        for symbol in ["tray.full.fill", "macwindow", "hand.raised.fill"] {
            try check(symbol, BotsBenefitRow(symbol: symbol, text: "Asks before any sensitive step"))
        }
    }

    /// The text size of a Markdown list reaches its checkbox already grown.
    @Test(arguments: [true, false])
    func theCheckboxOfAListKeepsTheGap(_ checked: Bool) throws {
        func row(_ size: CGFloat) -> some View {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                MarkdownTaskCheckbox(initial: checked, fontSize: size)
                Text("Check the links").font(.system(size: size))
            }
        }
        let usual = try gap(row(14), textSize: 16), largest = try gap(row(21), textSize: 24)
        #expect(largest >= usual - 0.5, "\(largest) pt at the largest text, \(usual) at the usual one")
    }

    @Test func theOtherRowsOfTheChatKeepTheGap() throws {
        try check("last seen", InlineLastSeenWorking(color: .black, fontSize: 14))
        let mac = TimelineHandoffEndpoint(instanceId: "claude-default", model: nil)
        try check("handoff", TimelineHandoffRow(from: [mac], to: mac, providers: [], pending: true))
        let palette = AgentThinkingIndicator.Palette(fg: .black, muted: .black, tertiary: .black)
        for style in [WorkingIndicatorStyle.claude, .minimal] {
            let usual = try gap(AgentWorkingRow(style: style, t: 0, elapsed: 5, palette: palette, animated: false), textSize: 16)
            let largest = try gap(AgentWorkingRow(style: style, t: 0, elapsed: 5, palette: palette, fontSize: 21, animated: false), textSize: 24)
            #expect(largest >= usual - 0.5, "\(style): \(largest) pt at the largest text, \(usual) at the usual one")
        }
    }
}
#endif
