import Foundation
import SwiftUI
import Testing
@testable import FondationKit
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Proof renders of the failure row (collapsed and with "Details" open, dark and light), written
/// to FONDATION_FAILURE_ROW_PROOF_DIR (on a simulator, TEST_RUNNER_FONDATION_FAILURE_ROW_PROOF_DIR
/// given to xcodebuild). Skipped when the variable is not set.
@Suite struct TimelineFailureRowProofHelper {
    #if os(macOS)
    static let width: CGFloat = 736, platform = "mac"
    #else
    static let width: CGFloat = 393, platform = "ios"
    #endif

    private func item(_ kind: [String: Any]) throws -> TurnItem {
        let json: [String: Any] = ["id": "itm_1", "thread_id": "thr_1", "run_id": "run_1", "ordinal": 4,
                                   "created_at_ms": Int64(Date().timeIntervalSince1970 * 1000) - 300_000,
                                   "updated_at_ms": 0, "kind": kind]
        return try JSONDecoder().decode(TurnItem.self, from: JSONSerialization.data(withJSONObject: json))
    }

    @MainActor @Test func renderFailureRows() throws {
        guard let dir = ProcessInfo.processInfo.environment["FONDATION_FAILURE_ROW_PROOF_DIR"] else { return }
        let auth = try item(["type": "error", "code": "auth", "provider_instance_id": "claude-work",
                             "message": "Not signed in for the account in ~/.claude-work. To fix it, run `CLAUDE_CONFIG_DIR=~/.claude-work claude /login` in a terminal.",
                             "detail": "Exit code: 1\nAccount folder: ~/.claude-work\nModel: claude-haiku-5-5\nResult error: Not logged in · Please run /login\nstderr: (empty)"])
        let session = try item(["type": "error", "code": "session_missing", "provider_instance_id": "claude-default",
                                "message": "The thread's previous Claude session is not in ~/.claude. Send again to start a new session.",
                                "detail": "Exit code: 1\nAccount folder: ~/.claude\nModel: claude-opus-5-5\nResult error: No conversation found with session ID: 0d3a4538-36a3-4d90-86e6-83d5523c3be1\nstderr (last lines):\nNo conversation found with session ID: 0d3a4538-36a3-4d90-86e6-83d5523c3be1"])
        for scheme in [ColorScheme.dark, .light] {
            for open in [false, true] {
                let view = VStack(alignment: .leading, spacing: 14) {
                    TimelineFailureRow(item: session, providerName: "Claude", modelId: "claude-opus-5-5", repeatCount: 3,
                                       onRetry: {}, detailsOpen: open)
                    TimelineFailureRow(item: auth, providerName: "Claude Work", modelId: "claude-haiku-5-5",
                                       onRetry: {}, onSwitchAccount: {})
                }
                .padding(20)
                .frame(width: Self.width)
                .background(scheme == .dark ? Color(white: 0.09) : Color.white)
                .environment(\.colorScheme, scheme)
                let r = ImageRenderer(content: view)
                r.scale = 2
                #if os(macOS)
                let tiff = try #require(r.nsImage?.tiffRepresentation)
                let png = try #require(NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]))
                #else
                r.scale = 3
                let png = try #require(r.uiImage?.pngData())
                #endif
                let name = "failure-row-\(Self.platform)-\(scheme == .dark ? "dark" : "light")\(open ? "-details" : "").png"
                try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
            }
        }
    }
}
