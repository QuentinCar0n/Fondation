import FondationKit
import SwiftUI

// [threads-B1] T3 iOS ThreadComposer.tsx pieces that Fondation's composer lacked:
// - compaction before send (compactBeforeSend): after a long pause on a big history, a control
//   with the token count; label "Next send compacts <n> tokens of history first" (hint "Keeps the
//   full history") or "Next send keeps all <n> tokens of history" (hint "Compacts first"). The
//   send compacts first (same rule as the Mac, ComposerTimelineExtras.compactionTokens);
// - "Model unavailable. Open model settings." over the composer when the thread's model is gone;
// - "This connection cannot control this task. You can still edit your draft." under the composer
//   when the connection lacks orchestration:operate (MobileThreadB2Scopes);
// - prompt suggestion: the empty composer shows the suggestion as its placeholder, hint "Space to
//   use"; typing a space takes it (daemon GET /api/threads/{id}/prompt-suggestion);
// - pasted text of 32 KB or more becomes a "pasted-text.txt" attachment; the send waits with
//   "Attaching pasted text". When it cannot be attached and would pass the input limit:
//   "Pasted text is too large for this message" / "Remove some text or an attachment, then paste again.".
// Test hooks: FONDATION_COMPACT_TOKENS forces the token count; FONDATION_TEST_MAX_UPLOAD_BYTES and
// FONDATION_TEST_MAX_INPUT_CHARS lower the paste limits.

@MainActor @Observable
final class MobileThreadB1ComposerState {
    static let shared = MobileThreadB1ComposerState()
    /// Threads whose next send keeps the full history (T3 fullHistoryThreadKeysAtom).
    var keepFullHistory: Set<String> = []
    var suggestion: [String: String] = [:]
    var tooLargePaste = false

    static let pasteThresholdBytes = 32 * 1024
    static var maxInputChars: Int { UserDefaults.standard.string(forKey: "FONDATION_TEST_MAX_INPUT_CHARS").flatMap(Int.init) ?? 120_000 }
    static var maxUploadBytes: Int { UserDefaults.standard.string(forKey: "FONDATION_TEST_MAX_UPLOAD_BYTES").flatMap(Int.init) ?? 50 * 1024 * 1024 }
    static let maxAttachments = 100

    /// Tokens of history the next send compacts first (nil: no compaction offered).
    func compactionTokens(_ store: FondationStoreViewModel, threadId: String) -> Int? {
        if let forced = UserDefaults.standard.string(forKey: "FONDATION_COMPACT_TOKENS").flatMap(Int.init) { return forced }
        guard let page = store.currentPage, page.thread.id == threadId,
              !page.thread.runState.isWorking, !page.thread.runState.isPausedLimit,
              let last = page.items.last else { return nil }
        let idleMs = Int64(Date().timeIntervalSince1970 * 1000) - last.updatedAtMs
        guard idleMs > 3_600_000 else { return nil }
        let start = page.items.lastIndex { $0.kind.type == "compaction" }.map { $0 + 1 } ?? 0
        let tokens = page.items[start...].reduce(0) { sum, i in
            let k = i.kind
            return sum + [k.text, k.command, k.path, k.title, k.markdown, k.message, k.summary, k.body, k.query].compactMap { $0 }.reduce(0) { $0 + $1.count }
        } / 4
        return tokens >= 20_000 ? tokens : nil
    }

    func compactsBeforeSend(_ store: FondationStoreViewModel, threadId: String) -> Bool {
        compactionTokens(store, threadId: threadId) != nil && !keepFullHistory.contains(threadId)
    }

    /// Compacts and waits for the compaction to end (60 s at most) before the message goes.
    func compactFirstIfNeeded(_ store: FondationStoreViewModel, threadId: String) async {
        guard compactsBeforeSend(store, threadId: threadId) else { return }
        await store.compactThread(threadId)
        for _ in 0..<240 {
            try? await Task.sleep(for: .milliseconds(250))
            if store.shell?.activeThreads.first(where: { $0.id == threadId })?.runState.isWorking != true { break }
        }
        keepFullHistory.remove(threadId)
    }

    /// T3 formatTokens: 1234 -> "1.2k", 48000 -> "48k".
    static func formatTokens(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: n % 1_000_000 == 0 ? "%.0fM" : "%.1fM", Double(n) / 1_000_000) }
        if n >= 10_000 { return "\(n / 1000)k" }
        if n >= 1000 { return String(format: "%.1fk", Double(n) / 1000) }
        return "\(n)"
    }

    /// T3 isModelSelectionUnavailable: the thread's provider is gone or no longer lists its model.
    static func modelUnavailable(_ store: FondationStoreViewModel, thread: ThreadSummary?) -> Bool {
        guard store.isConnected, let t = thread, !store.providers.isEmpty else { return false }
        let pid = t.providerInstanceId
        guard let p = store.providers.first(where: { $0.instanceId == pid }) else { return true }
        if !p.available { return true }
        if let m = t.modelId, !m.isEmpty, !p.models.isEmpty, !p.models.contains(where: { $0.id == m }) { return true }
        return false
    }

    func loadSuggestion(_ store: FondationStoreViewModel, threadId: String) async {
        let s = await store.promptSuggestion(threadId: threadId)
        suggestion[threadId] = s?.text
    }

    /// T3 pastedTextDisposition: a big paste becomes an attachment when it can be attached.
    enum PasteOutcome { case inline, attach(String), tooLarge }
    static func classifyPaste(inserted: String, resultingCount: Int, attachmentCount: Int) -> PasteOutcome {
        let bytes = inserted.utf8.count
        let exceeds = resultingCount > maxInputChars
        guard exceeds || bytes >= pasteThresholdBytes else { return .inline }
        let canAttach = attachmentCount < maxAttachments && bytes <= maxUploadBytes
        if canAttach { return .attach(inserted) }
        return exceeds ? .tooLarge : .inline
    }

    /// T3 nextPastedTextFileName.
    static func pastedFileName(existing: [String]) -> String {
        let names = Set(existing.map { $0.lowercased() })
        if !names.contains("pasted-text.txt") { return "pasted-text.txt" }
        var n = 2
        while names.contains("pasted-text-\(n).txt") { n += 1 }
        return "pasted-text-\(n).txt"
    }
}

/// Compaction control of the composer row (T3 compactControl).
struct MobileThreadB1CompactControl: View {
    let store: FondationStoreViewModel
    let threadId: String
    private var state = MobileThreadB1ComposerState.shared

    init(store: FondationStoreViewModel, threadId: String) {
        self.store = store
        self.threadId = threadId
    }

    var body: some View {
        if let n = state.compactionTokens(store, threadId: threadId) {
            let t = MobileThreadB1ComposerState.formatTokens(n)
            let keep = state.keepFullHistory.contains(threadId)
            Button {
                if keep { state.keepFullHistory.remove(threadId) } else { state.keepFullHistory.insert(threadId) }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.down.right.and.arrow.up.left").font(.system(size: 12))
                    Text(t).font(.system(size: 13, weight: .medium)).monospacedDigit()
                }
                .foregroundStyle(keep ? T3M.muted : T3M.fg)
                .padding(.horizontal, 8).frame(height: 30)
                .background(keep ? Color.clear : T3M.fg.opacity(0.08), in: Capsule())
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!MobileThreadB2Scopes.shared.canOperateThread)
            .accessibilityLabel(keep ? "Next send keeps all \(t) tokens of history" : "Next send compacts \(t) tokens of history first")
            .accessibilityHint(keep ? "Compacts first" : "Keeps the full history")
            .accessibilityAddTraits(keep ? [] : .isSelected)
        }
    }
}

/// "Model unavailable. Open model settings." above the composer.
struct MobileThreadB1ModelUnavailable: View {
    let store: FondationStoreViewModel
    let thread: ThreadSummary?
    let openSettings: () -> Void

    var body: some View {
        if MobileThreadB1ComposerState.modelUnavailable(store, thread: thread) {
            Button(action: openSettings) {
                Text("Model unavailable. Open model settings.")
                    .font(.system(size: 14, weight: .medium)).foregroundStyle(T3M.primary)
                    .frame(maxWidth: .infinity).padding(.vertical, 6)
            }
            .buttonStyle(.plain)
        }
    }
}

/// "This connection cannot control this task. You can still edit your draft." under the composer.
struct MobileThreadB1OperateDenied: View {
    let store: FondationStoreViewModel
    private var scopes = MobileThreadB2Scopes.shared

    init(store: FondationStoreViewModel) { self.store = store }

    var body: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: 0) // keeps the view alive so the task below runs
            if store.isConnected && !scopes.canOperateThread {
                Text("This connection cannot control this task. You can still edit your draft.")
                    .font(.system(size: 12)).foregroundStyle(T3M.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 8).padding(.horizontal, 4)
            }
        }
        .task(id: store.baseURL) { await scopes.load(store.baseURL) }
    }
}
