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
        let steps = FChecklist.steps([
            TodoEntryDTO(title: "Read the timeline renderers", status: "completed"),
            TodoEntryDTO(title: "Add the shared checklist card", status: "in_progress"),
            TodoEntryDTO(title: "Wire it on Mac and iOS", status: "pending"),
            TodoEntryDTO(title: "Build both apps", status: "pending"),
        ])
        for scheme in [ColorScheme.dark, .light] {
            let view = VStack(alignment: .leading, spacing: 14) {
                FChecklistCard(intro: FChecklist.intro(steps), steps: steps)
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
}
#endif
