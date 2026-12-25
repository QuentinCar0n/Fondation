import SwiftUI
import Testing
@testable import FondationKit

/// [CORE-1] The approval card's layout rules: plain-words header, one primary action, buttons that
/// stack at accessibility text sizes, a long target that folds, one glyph per answered state.
@MainActor
@Suite struct ApprovalCardLayoutTests {
    private func card(_ subject: ApprovalSubject, message: String, command: String?) -> ApprovalCard {
        ApprovalCard(subject: subject, message: message, command: command, disabled: false) { _ in }
    }

    @Test func threadCardSpeaksPlainWords() {
        let s = card(.command, message: "Exécuter la commande shell", command: "git push origin main").summary
        #expect(s.headline == "Exécuter la commande shell")
        #expect(card(.command, message: "Run command", command: "git push origin main").summary.headline == "Run a command")
        #expect(s.risk == nil)
        #expect(card(.command, message: "Run tests", command: "rm -rf build").summary.risk == .destructive)
    }

    @Test func botCardKeepsItsSentence() {
        let s = card(.bot, message: "Ops wants to open TextEdit", command: nil).summary
        #expect(s.headline == "Ops wants to open TextEdit")
        #expect(s.request == nil && !s.givesNoDetail)
    }

    @Test func buttonsStackOnlyAtAccessibilitySizes() {
        #expect(!ApprovalActions.stacks(size: .regular, typeSize: .large))
        #expect(!ApprovalActions.stacks(size: .regular, typeSize: .xxxLarge))
        #expect(ApprovalActions.stacks(size: .regular, typeSize: .accessibility1))
        #expect(ApprovalActions.stacks(size: .regular, typeSize: .accessibility5))
        // The compact Today row never stacks.
        #expect(!ApprovalActions.stacks(size: .compact, typeSize: .accessibility5))
    }

    #if os(macOS)
    /// Every height the command box had at that width, from its first frame on.
    private func heights(_ text: String, width: CGFloat, textSize: CGFloat) async throws -> [CGFloat] {
        var fonts = AppFonts()
        fonts.textSize = textSize
        final class Seen { var heights: [CGFloat] = [] }
        let seen = Seen()
        let host = NSHostingView(rootView: ApprovalCommandBox(text: text)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { seen.heights.append($0) }
            .frame(width: width)
            .frame(height: 900, alignment: .top)
            .environment(\.appFonts, fonts))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: width, height: 900), styleMask: [], backing: .buffered, defer: true)
        window.contentView = host
        for i in 0..<200 where i < 4 || seen.heights.isEmpty {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        return seen.heights
    }

    /// "Show all" is there when the drawn text is cut, and only then: at the width of a phone, of a chat and
    /// of a wide window, at each text size. The box has its height from the first frame.
    @Test(arguments: [300, 620, 1000] as [CGFloat], [16, 20, 24] as [CGFloat])
    func showAllIsThereWhenTheTextIsCut(width: CGFloat, textSize: CGFloat) async throws {
        func height(_ text: String) async throws -> CGFloat {
            let all = try await heights(text, width: width, textSize: textSize)
            #expect(all.count == 1, "the box moved: \(all)")
            return try #require(all.last)
        }
        let one = try await height("x"), four = try await height("x\nx\nx\nx")
        // How many characters one drawn line holds.
        var (fits, over) = (1, 400)
        while over - fits > 1 {
            let middle = (fits + over) / 2
            if try await height(String(repeating: "x", count: middle)) == one { fits = middle } else { over = middle }
        }
        #expect(fits > 10 && fits < 399)
        let button: CGFloat = 20
        #expect(try await height(String(repeating: "x", count: fits * 4)) == four, "four whole lines, no button")
        #expect(try await height(String(repeating: "x", count: fits * 4 + 1)) > four + button, "one character more")
        #expect(try await height("x\nx\nx\nx\nx") > four + button, "five short lines")
        #expect(try await height("Widget: Unread\nEach refresh:\n" + String(repeating: "x", count: fits + 1) + "\nFolder: /tmp") > four + button,
                "a line that wraps")
        #expect(try await height(String(repeating: "x", count: 20_000)) > four + button, "a text too long to measure")
    }
    #endif

    /// The outline fills whole pixels on every screen: on a 1x screen each edge is as strong as on a 2x one.
    @Test func theOutlineIsWholeAtEveryScale() throws {
        var strength: Int?
        for scale in [2, 1, 3] as [CGFloat] {
            let view = Color.white.frame(width: 100, height: 60).modifier(ApprovalCardSurface())
                .frame(width: 140).environment(\.colorScheme, .light).environment(\.displayScale, scale)
            let renderer = ImageRenderer(content: view)
            renderer.scale = scale
            let image = try #require(renderer.cgImage)
            let (w, h) = (image.width, image.height)
            var pixels = [UInt8](repeating: 255, count: w * h * 4)
            let context = try #require(CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                                 space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            let red = { (x: Int, y: Int) in Int(pixels[(y * w + x) * 4]) }
            let whole = strength ?? red(0, h / 2)
            strength = whole
            #expect(whole < 250)
            for (edge, value) in [("left", red(0, h / 2)), ("right", red(w - 1, h / 2)), ("top", red(w / 2, 0)), ("bottom", red(w / 2, h - 1))] {
                #expect(abs(value - whole) <= 2, "\(edge) edge at \(scale)x: \(value), not \(whole)")
            }
        }
    }

    @Test func oneGlyphPerAnsweredState() {
        #expect(ApprovalTraceLine.symbol(.once) == "checkmark")
        #expect(ApprovalTraceLine.symbol(.session) == "checkmark")
        #expect(ApprovalTraceLine.symbol(.decline) == "xmark")
        #expect(ApprovalTraceLine.symbol(nil) == "clock")
    }

    @Test func unansweredRequestReadsExpired() {
        // The daemon closes a request nobody answered as a decline with a note; the line says Expired.
        let expired: [ApprovalDecisionValue] = [
            .deny(feedback: "Expired: the agent no longer waits for this answer."),
            .deny(feedback: "timeout"),
        ]
        for d in expired {
            #expect(d.expired && !d.stopped)
            #expect(d.shownScope == nil)
            #expect(d.outcomeWord == "Expired")
            #expect(ApprovalTraceLine.symbol(for: d) == "clock")
            // The E2E value stays the daemon's decision string.
            #expect(d.scope.decision == "decline")
        }
        // The run stopped before an answer (a Stop, a crash, a restart): Stopped, square glyph.
        let stopped = ApprovalDecisionValue.deny(feedback: "stopped")
        #expect(stopped.stopped && !stopped.expired)
        #expect(stopped.shownScope == nil)
        #expect(stopped.outcomeWord == "Stopped")
        #expect(ApprovalTraceLine.symbol(for: stopped) == "stop")
        #expect(stopped.scope.decision == "decline")
        // A real decline, with or without a note, stays Declined.
        for d in [ApprovalDecisionValue.deny(feedback: nil), .deny(feedback: "use staging")] {
            #expect(!d.expired && !d.stopped)
            #expect(d.outcomeWord == "Declined")
            #expect(ApprovalTraceLine.symbol(for: d) == "xmark")
        }
        #expect(ApprovalTraceLine.symbol(for: nil) == "clock")
        #expect(ApprovalDecisionValue.approveOnce.shownScope == .once)
        #expect(ApprovalDecisionValue.approveSession.shownScope == .session)
    }

    @Test func everyVerbStaysReachable() {
        // Allow and Not now are buttons; every other verb is in the menu. Nothing is dropped.
        // "Always allow" exists on a saved password card only, "Unlock" on a locked manager's (#2).
        let secret = ApprovalVerb.secretButtons + ApprovalVerb.moreForSecret(choices: ApprovalScope.allCases)
        let menu = ApprovalVerb.more(for: .bot, appName: "TextEdit", allowsNote: true)
        let all = Set(ApprovalVerb.buttons + menu + secret + [ApprovalVerb.primary(requestId: "secapr_unlock_1")])
        #expect(all == Set(ApprovalVerb.allCases))
    }
}
