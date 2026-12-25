import FondationKit
import SwiftUI

// [threads-B] useStartSideChat.ts + use-thread-composer-state `/side <question>`:
// - empty question: alert "Ask a side question" / "Type the question after /side, then send it.";
// - the side chat is created next to the thread (daemon create_thread, is_side_chat, parent);
//   refused: "Side chat not started" with the daemon's reason, else "Could not start a side chat.";
// - it must reach this device (shell): "The side chat was created, but it did not reach this
//   device." / "The side chat is no longer available.", and the empty side chat is dropped;
// - the composer's permission mode differs from the side chat's: it is set first, refused:
//   "Could not set the side chat's permission mode.";
// - the question is sent there, refused: "Could not send the side chat message.";
// - on success the side chat opens; on failure the question returns to the composer.
// Debug test hook (DEBUG builds only): -FONDATION_TEST_SIDECHAT_FAIL reach|gone|mode|send makes that
// step fail after the side chat was really created, to show each message.

@MainActor
enum MobileThreadBSideChat {
    struct Failure { let title: String; let message: String }

    static var testFail: String? {
        #if DEBUG
        return UserDefaults.standard.string(forKey: "FONDATION_TEST_SIDECHAT_FAIL")
        #else
        return nil
        #endif
    }

    private static func dispatch(_ base: URL, _ command: [String: Any]) async -> (Int, String) {
        var req = URLRequest(url: base.appendingPathComponent("api/dispatch"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["idempotency_key": "k_\(UUID().uuidString)", "command": command])
        req.timeoutInterval = 20
        guard let (d, r) = try? await DaemonClient.shared.data(for: req), let http = r as? HTTPURLResponse else { return (0, "") }
        return (http.statusCode, String(data: d, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
    }

    private static func ok(_ s: Int) -> Bool { (200..<300).contains(s) }

    /// nil: started and opened. Otherwise the alert to show (the question goes back to the composer).
    static func start(store: FondationStoreViewModel, parent: ThreadSummary, question: String,
                      attachments: [AssetRef], runtimeMode: String, provider: String?, model: String?) async -> Failure? {
        let base = store.baseURL
        let tid = "thr_\(UUID().uuidString.prefix(8).lowercased())"
        let parentMode = parent.runtimeMode
        let (cs, ctext) = await dispatch(base, [
            "type": "create_thread", "thread_id": tid, "project_id": parent.projectId,
            // The start of the question: the daemon recognises it and asks the model for a title (#22).
            "title": W4ThreadTitle.title(text: question, attachments: attachments.count),
            "provider_instance_id": provider ?? parent.providerInstanceId, "model_id": (model ?? parent.modelId) as Any,
            "runtime_mode": parentMode, "interaction_mode": "default", "use_worktree": false,
            "base_branch": NSNull(), "parent_thread_id": parent.id, "link_origin": NSNull(), "is_side_chat": true,
        ])
        guard ok(cs) else { return Failure(title: "Side chat not started", message: ctext.isEmpty ? "Could not start a side chat." : ctext) }
        // Drops the empty side chat a failed start leaves behind.
        func discard() async { _ = await dispatch(base, ["type": "delete_thread", "thread_id": tid]); await store.refreshShell() }
        if testFail == "gone" { _ = await dispatch(base, ["type": "delete_thread", "thread_id": tid]) }
        var reached = false
        for _ in 0..<3 where testFail != "reach" {
            await store.refreshShell()
            if store.shell?.activeThreads.contains(where: { $0.id == tid }) == true { reached = true; break }
            if testFail == "gone" { break }
            try? await Task.sleep(nanoseconds: 400_000_000)
        }
        if testFail == "gone" {
            await discard()
            return Failure(title: "Side chat not started", message: "The side chat is no longer available.")
        }
        guard reached else {
            await discard()
            return Failure(title: "Side chat not started", message: "The side chat was created, but it did not reach this device.")
        }
        if runtimeMode != parentMode || testFail == "mode" {
            let (ms, mtext) = testFail == "mode" ? (400, "") : await dispatch(base, [
                "type": "update_thread", "thread_id": tid, "title": NSNull(), "provider_instance_id": NSNull(), "model_id": NSNull(),
                "runtime_mode": runtimeMode, "interaction_mode": NSNull(), "pinned": NSNull(), "group_name": NSNull(),
            ])
            if !ok(ms) {
                await discard()
                return Failure(title: "Side chat not started", message: mtext.isEmpty ? "Could not set the side chat's permission mode." : mtext)
            }
        }
        let atts: [[String: Any]] = attachments.map { ["hash_blake3": $0.hashBlake3, "filename": $0.filename, "mime": $0.mime, "size_bytes": $0.sizeBytes] }
        let (ss, stext) = testFail == "send" ? (400, "") : await dispatch(base, [
            "type": "send_turn", "thread_id": tid, "run_id": "run_\(UUID().uuidString.prefix(8).lowercased())", "text": question,
            "attachments": atts, "model_id": model as Any, "provider_instance_id": provider as Any,
            "runtime_mode": runtimeMode, "interaction_mode": "default",
        ])
        if !ok(ss) {
            await discard()
            return Failure(title: "Side chat not started", message: stext.isEmpty ? "Could not send the side chat message." : stext)
        }
        await store.refreshShell()
        NotificationCenter.default.post(name: .mobileOpenThreadFromIssue, object: tid)
        return nil
    }
}
