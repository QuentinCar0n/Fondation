import Foundation
import ImageIO
import SwiftUI
import Testing
@testable import FondationKit

/// FondationUI (lot 1 of the UI simplification): metrics, tones, and every shared component renders
/// with a real size. With FONDATION_RENDER_DIR set, writes a light and a dark gallery PNG.
@MainActor
struct FondationUITests {
    @Test func metricsArePositiveAndOrdered() {
        #expect(FMetrics.rowMinHeight > 0)
        #expect(FMetrics.rowVPadding > 0)
        #expect(FMetrics.cornerRadius > 0)
        #expect(FMetrics.hPadding > 0)
        #expect(FMetrics.gap > FMetrics.headerSpacing)
        #expect(FMetrics.pillHeight < FMetrics.rowMinHeight)
        // A row is tall enough to hold its padding and one line of text.
        #expect(FMetrics.rowMinHeight >= 2 * FMetrics.rowVPadding + 16)
    }

    @Test func metricsMatchThePlan() {
        #if os(macOS)
        #expect(FMetrics.rowMinHeight == 36)
        #expect(FMetrics.cornerRadius == 10)
        #expect(FMetrics.headerSize == 13)
        #else
        #expect(FMetrics.rowMinHeight == 44)
        #expect(FMetrics.headerSize == 15)
        #endif
    }

    @Test func tonesAreSevenDistinctSemanticColors() {
        #expect(FTone.allCases.count == 7)
        #expect(FTone.allCases.map(\.rawValue) == ["neutral", "accent", "success", "warning", "danger", "needsYou", "proactive"])
        #expect(Set(FTone.allCases.map { "\($0.color)" }).count == 7)
    }

    @Test func statusCapsuleTonesMapToFTones() {
        #expect(StatusCapsule.Tone.progress.fTone == .warning)
        #expect(StatusCapsule.Tone.failure.fTone == .danger)
        #expect(StatusCapsule.Tone.success.fTone == .success)
    }

    @Test func componentsRenderWithARealSize() throws {
        let views: [(String, AnyView)] = [
            ("pill", AnyView(FPill("Beta"))),
            ("pill icon tone", AnyView(FPill("Merged", systemImage: "checkmark", tone: .success))),
            ("pill chrome", AnyView(Text("bug").fPillChrome(tone: .danger))),
            ("header", AnyView(FSectionHeader("Appearance", footer: "Theme and text size").frame(width: 300))),
            ("error", AnyView(FInlineError("Couldn't load chats", detail: "HTTP 502", retry: {}).frame(width: 320))),
            ("empty", AnyView(FEmptyState("No chats", systemImage: "bubble.left", message: "Start one.", action: ("New chat", {})).frame(width: 320, height: 240))),
            ("group", AnyView(Text("Row").padding().fGroupBackground())),
        ]
        for (name, view) in views {
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            let image = try #require(renderer.cgImage, "\(name) did not render")
            #expect(image.width > 0 && image.height > 0, "\(name)")
        }
        // A pill is no taller than its metric (single line, fixed size).
        let pill = ImageRenderer(content: FPill("Beta"))
        pill.scale = 1
        let pillImage = try #require(pill.cgImage)
        #expect(CGFloat(pillImage.height) <= FMetrics.pillHeight + 1)
    }

    @Test func galleryRender() throws {
        guard let dir = ProcessInfo.processInfo.environment["FONDATION_RENDER_DIR"] else { return }
        for dark in [false, true] {
            let scheme: ColorScheme = dark ? .dark : .light
            let view = VStack(alignment: .leading, spacing: 14) {
                FSectionHeader("Pills", footer: "FPill and fPillChrome")
                HStack(spacing: 6) {
                    ForEach(FTone.allCases, id: \.self) { tone in FPill(tone.rawValue.capitalized, tone: tone) }
                    FPill("On this Mac", systemImage: "desktopcomputer")
                }
                .padding(.horizontal, FMetrics.hPadding)
                FSectionHeader("Group")
                VStack(spacing: 0) {
                    HStack { Text("Ask before deleting"); Spacer(); Text("On").foregroundStyle(.secondary) }
                        .padding(.horizontal, FMetrics.hPadding).frame(minHeight: FMetrics.rowMinHeight)
                    Divider().padding(.leading, FMetrics.hPadding)
                    HStack { Text("Theme"); Spacer(); FPill("Default", tone: .accent) }
                        .padding(.horizontal, FMetrics.hPadding).frame(minHeight: FMetrics.rowMinHeight)
                }
                .fGroupBackground()
                FSectionHeader("Inline error")
                FInlineError("Couldn't reach the Mac", detail: "Connection refused", retry: {})
                    .padding(.horizontal, FMetrics.hPadding)
                FEmptyState("No chats yet", systemImage: "bubble.left.and.bubble.right",
                            message: "Ask Fondation to change your code.", action: ("New chat", {}))
                    .frame(height: 220)
                HStack(spacing: 8) {
                    StatusCapsule(tone: .progress, title: "Mac is reconnecting…", actionTitle: "Retry", action: {})
                    ConnectionStatusPill(offline: true, muted: .secondary, danger: .red)
                }
            }
            .padding(20)
            .frame(width: 520)
            .background(dark ? Color(white: 0.11) : Color.white)
            .environment(\.colorScheme, scheme)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            let image = try #require(renderer.cgImage)
            try FondationUITests.writePNG(image, to: URL(fileURLWithPath: dir).appendingPathComponent("fondation-ui-\(dark ? "dark" : "light").png"))
        }
    }

    static func writePNG(_ image: CGImage, to url: URL) throws {
        let data = NSMutableData()
        let dest = try #require(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        #expect(CGImageDestinationFinalize(dest))
        try (data as Data).write(to: url)
    }
}
