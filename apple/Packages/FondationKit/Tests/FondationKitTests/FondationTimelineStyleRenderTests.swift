#if os(macOS)
import AppKit
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import FondationKit

/// Proof render of the calm timeline pieces, written only when FONDATION_TIMELINE_CAPTURE names a folder.
@MainActor
struct FondationTimelineStyleRenderTests {
    @Test func renderTimelinePieces() throws {
        guard let dir = ProcessInfo.processInfo.environment["FONDATION_TIMELINE_CAPTURE"] else { return }
        for scheme in [ColorScheme.dark, .light] {
            let view = VStack(alignment: .leading, spacing: 14) {
                FInlineNotice(content: .make(level: nil, title: "Claude Code notice",
                                             message: "The permission prompt was skipped because the session runs in bypass mode."),
                              open: true)
                FInlineNotice(content: .make(level: "info", title: nil, message: "Merged back from main"))
                HStack(spacing: 6) {
                    Text("Ran 3 commands, edited 2 files").font(.system(size: 13))
                    Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                }
                .foregroundStyle(FStyle.textMuted(scheme))
                FActivityRow(label: "Running a command", detail: "xcodebuild -scheme FondationMac build",
                             startedAtMs: Int64(Date().timeIntervalSince1970 * 1000) - 29_000)
            }
            .padding(20)
            .frame(width: 520, alignment: .leading)
            .background(scheme == .dark ? Color(white: 0.09) : Color.white)
            .environment(\.colorScheme, scheme)
            let r = ImageRenderer(content: view)
            r.scale = 2
            let img = try #require(r.cgImage)
            let url = URL(fileURLWithPath: dir).appendingPathComponent("timeline-pieces-\(scheme == .dark ? "dark" : "light").png")
            let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(dest, img, nil)
            #expect(CGImageDestinationFinalize(dest))
        }
    }

    /// The plan card in both designs: carried over, live, folded, all done.
    @Test func renderPlanCards() throws {
        guard let dir = ProcessInfo.processInfo.environment["FONDATION_TIMELINE_CAPTURE"] else { return }
        func steps(_ states: [String]) -> [FChecklistStep] {
            let titles = ["Read Wi-Fi link and nearby networks", "Measure latency, loss, DNS and speed",
                          "Check Mac settings that hurt Wi-Fi, then the login items that hold the radio and the VPN profile left by the old client",
                          "Check iPad on the network", "Rank problems and fixes"]
            return FChecklist.steps(zip(titles, states).map { TodoEntryDTO(title: $0, status: $1) })
        }
        let open = steps(["completed", "in_progress", "pending", "pending", "pending"])
        let done = steps(["completed", "completed", "completed", "completed", "completed"])
        PlanFolds.shared.set(false, "folded")
        PlanFolds.shared.set(true, "open")
        for scheme in [ColorScheme.dark, .light] {
            let view = HStack(alignment: .top, spacing: 24) {
                VStack(spacing: 14) {
                    FPlanDeskCard(planId: "open", steps: open, place: .carried)
                    FPlanDeskCard(planId: "open", steps: open, place: .live)
                    FPlanDeskCard(planId: "folded", steps: open, place: .carried)
                    FPlanDeskCard(planId: "folded", steps: done, place: .still)
                }
                .frame(width: 560)
                VStack(spacing: 14) {
                    FPlanTouchCard(planId: "folded", steps: open, place: .carried, opensByDefault: false)
                    FPlanTouchCard(planId: "folded", steps: open, place: .live, opensByDefault: false)
                    FPlanTouchCard(planId: "folded", steps: done, place: .still, opensByDefault: false)
                    FPlanTouchCard(planId: "open", steps: open, place: .carried, opensByDefault: false)
                }
                .frame(width: 366)
            }
            .padding(20)
            .background(scheme == .dark ? Color.black : Color.white)
            .environment(\.colorScheme, scheme)
            let r = ImageRenderer(content: view)
            r.scale = 2
            let img = try #require(r.cgImage)
            let url = URL(fileURLWithPath: dir).appendingPathComponent("plan-cards-\(scheme == .dark ? "dark" : "light").png")
            let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(dest, img, nil)
            #expect(CGImageDestinationFinalize(dest))
        }
    }
}
#endif
