import Foundation
import SwiftUI
import Testing
@testable import FondationKit
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Proof renders of a Health chat's user message: before (the raw `<health_summary>` in the
/// bubble), after (question + chip) and after with the chip open, Mac and phone styles, dark and
/// light. Written to FONDATION_HEALTH_CHIP_PROOF_DIR; skipped when the variable is not set.
@Suite struct HealthSummaryChipProofHelper {
    static let question = "Look at my steps over the last 30 days. What stands out, and what should I keep an eye on?"
    static let context = """
    Health summary from Apple Health (iPhone), daily summaries computed on the phone, 2026-11-17 to 2026-12-16 (30 days). Read only; values are daily averages unless noted.
    - Steps (steps per day): average 20,069, low 23, high 34,780, previous period 13,980 (+43.6%), 30/30 days with data
    """

    private func item(_ id: String, _ text: String) throws -> TurnItem {
        let json: [String: Any] = ["id": id, "thread_id": "thr_1", "run_id": "run_1", "ordinal": 2,
                                   "created_at_ms": Int64(Date().timeIntervalSince1970 * 1000) - 300_000,
                                   "updated_at_ms": 0,
                                   "kind": ["type": "user_message", "text": text, "attachments": [Any](), "is_steer": false]]
        return try JSONDecoder().decode(TurnItem.self, from: JSONSerialization.data(withJSONObject: json))
    }

    @MainActor @Test func renderHealthChatBubble() throws {
        guard let dir = ProcessInfo.processInfo.environment["FONDATION_HEALTH_CHIP_PROOF_DIR"] else { return }
        let message = HealthModel.chatMessage(prompt: Self.question, context: Self.context)
        // "Before": the same message with the block not recognized (a zero-width space before the
        // tag), which is exactly how the bubble drew it before the chip.
        let raw = message.replacingOccurrences(of: "\n<health_summary", with: "\n\u{200B}<health_summary")
        let cases: [(String, String, Bool)] = [("before", raw, false), ("after", message, false), ("after-open", message, true)]
        for mobile in [false, true] {
            for scheme in [ColorScheme.dark, .light] {
                for (name, text, open) in cases {
                    let id = "itm_\(name)_\(mobile)_\(scheme)"
                    if open { TimelineExpandedMessages.shared.ids.insert("health_summary:\(id)") }
                    let view = TimelineUserMessageRow(item: try item(id, text), callbacks: TurnItemCallbacks())
                        .padding(20)
                        .frame(width: mobile ? 393 : 736)
                        .background(scheme == .dark ? Color(white: 0.09) : Color.white)
                        .environment(\.colorScheme, scheme)
                        .environment(\.timelineMobileActions, mobile)
                    let r = ImageRenderer(content: view)
                    r.scale = 2
                    #if os(macOS)
                    let tiff = try #require(r.nsImage?.tiffRepresentation)
                    let png = try #require(NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]))
                    #else
                    let png = try #require(r.uiImage?.pngData())
                    #endif
                    let file = "\(name)-\(mobile ? "phone" : "mac")-\(scheme == .dark ? "dark" : "light").png"
                    try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent(file))
                }
            }
        }
    }
}
