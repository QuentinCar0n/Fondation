import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// Failed turn in the feed, drawn like the other system rows (TimelineHandoffRow, T3 WorkLogRow):
// a 24 pt icon slot with a small muted warning glyph, one line "<Provider> couldn't respond:
// <reason>", a relative time, then quiet text actions "Retry" and "Details". No card, no border:
// the reason itself is what stands out. "Details" opens the daemon's technical detail (exit code,
// stderr tail) inline, with a copy button. Consecutive identical failures show once, with a count.

/// Failures that repeat: the same cause (code, message, account) with only the user's new
/// messages and the failed runs' own steps between them. Only the last one of a streak is drawn;
/// it carries the count.
public struct TimelineFailureStreaks: Equatable, Sendable {
    /// Earlier failures of a streak, left out of the feed, and the copies of a message that the
    /// old Retry sent again after a failure (same text and attachments as the failed message).
    public private(set) var hidden: Set<String> = []
    /// Runs of the hidden failures: their steps ("Worked for") leave the feed with them.
    public private(set) var hiddenRuns: Set<String> = []
    /// Last failure of a streak (the one drawn) and how many times it happened.
    public private(set) var counts: [String: Int] = [:]

    /// Items between two failures that keep the streak going: what the user sent again.
    static let quietTypes: Set<String> = ["user_message", "checkpoint"]

    public init(_ items: [TurnItem]) {
        let failedRuns = Set(items.lazy.filter { $0.kind.type == "error" }.map(\.runId))
        var current: (id: String, run: String, key: String, count: Int)?
        // Last message that started a turn: a copy of it sent right after its failure is a retry.
        var lastPrompt: TurnItem?
        func close() {
            if let c = current, c.count > 1 { counts[c.id] = c.count }
            current = nil
        }
        for (index, item) in items.enumerated() {
            let type = item.kind.type
            if type == "error" {
                let key = Self.key(item, provider: Self.failedProvider(item, at: index, in: items, current: nil))
                if let c = current, c.key == key {
                    hidden.insert(c.id)
                    hiddenRuns.insert(c.run)
                    current = (item.id, item.runId, key, c.count + 1)
                } else {
                    close()
                    current = (item.id, item.runId, key, 1)
                }
            } else if type == "user_message" {
                if current != nil, let p = lastPrompt, Self.isResend(item, of: p) {
                    hidden.insert(item.id)
                } else if item.kind.isSteer != true {
                    lastPrompt = item
                }
                continue
            } else if Self.quietTypes.contains(type) || (failedRuns.contains(item.runId) && type != "assistant_message") {
                continue
            } else {
                close()
            }
        }
        close()
        // A run id shared with a run that answered never hides anything.
        hiddenRuns.remove("")
    }

    /// The feed without the hidden failures and their runs' steps, user messages kept (identity
    /// when nothing repeats).
    public static func visible(_ items: [TurnItem]) -> [TurnItem] {
        guard items.contains(where: { $0.kind.type == "error" }) else { return items }
        let streaks = TimelineFailureStreaks(items)
        guard !streaks.hidden.isEmpty else { return items }
        return items.filter {
            !streaks.hidden.contains($0.id)
                && ($0.kind.type == "user_message" || !streaks.hiddenRuns.contains($0.runId))
        }
    }

    /// `item` is the same message as `prompt` sent again (Retry before the daemon's retry-turn).
    static func isResend(_ item: TurnItem, of prompt: TurnItem) -> Bool {
        item.kind.isSteer != true && prompt.kind.isSteer != true
            && (item.kind.text ?? "") == (prompt.kind.text ?? "")
            && !(item.kind.text ?? "").isEmpty
            && (item.kind.attachments ?? []).map(\.hashBlake3) == (prompt.kind.attachments ?? []).map(\.hashBlake3)
            && item.kind.sender == nil && prompt.kind.sender == nil
    }

    static func key(_ item: TurnItem, provider: String?) -> String {
        [item.kind.code ?? "", item.kind.message ?? "", provider ?? ""].joined(separator: "\u{1F}")
    }

    /// Account that ran a failed turn: the item's own `provider_instance_id`; for older items, the
    /// source of the next context handoff (the thread switched away from it), else `current`.
    public static func failedProvider(_ item: TurnItem, at index: Int? = nil, in items: [TurnItem],
                                      current: String?) -> String? {
        if let p = item.kind.providerInstanceId, !p.isEmpty { return p }
        let start = (index ?? items.firstIndex { $0.id == item.id } ?? items.count) + 1
        if start < items.count,
           let handoff = items[start...].first(where: { $0.kind.type == "handoff" && !$0.isModelSwitch }),
           let from = handoff.kind.fromProvider, !from.isEmpty {
            return from
        }
        return current
    }
}

/// A failed turn of the feed, wired to the store: account name, repeat count, Retry.
public struct TimelineFailureItemRow: View {
    @Environment(\.timelineStore) private var store
    let item: TurnItem
    let onSwitchAccount: (() -> Void)?

    public init(item: TurnItem, onSwitchAccount: (() -> Void)? = nil) {
        self.item = item
        self.onSwitchAccount = onSwitchAccount
    }

    public var body: some View {
        let page = [store?.currentPage, store?.sideChatPage].compactMap { $0 }.first { $0.thread.id == item.threadId }
        let items = page?.items ?? []
        let current = page?.thread.providerInstanceId
        let providerId = TimelineFailureStreaks.failedProvider(item, in: items, current: current)
        let provider = providerId.flatMap { id in store?.providers.first { $0.instanceId == id } }
        let count = TimelineFailureStreaks(items).counts[item.id] ?? 1
        // Retry runs the same message again on the same account, while nothing newer was sent
        // and nothing runs. A retry adds no user message: a newer run (another run id after this
        // row) also means it was already retried.
        let prompt = items.last { $0.kind.type == "user_message" && $0.kind.isSteer != true && $0.ordinal < item.ordinal }
        let answeredSince = Self.handledSince(item, in: items)
        let sameAccount = providerId == nil || current == nil || providerId == current
        // A restart's row resumes the agent's session instead of sending the message again.
        let restart = item.kind.code == RestartResume.code
        let canRetry = (restart || (prompt?.kind.text?.isEmpty == false && sameAccount)) && !answeredSince
            && page?.thread.runState.isWorking != true && store != nil
        TimelineFailureRow(
            item: item,
            providerName: provider?.label ?? providerId.map(Self.fallbackName),
            modelId: page?.thread.modelId,
            repeatCount: count,
            onRetry: canRetry ? {
                if restart {
                    Task { await store?.resumeAfterRestart(threadId: item.threadId) }
                    return
                }
                guard let store, let prompt, let text = prompt.kind.text else { return }
                Task {
                    await store.retryFailedTurn(threadId: item.threadId, fallbackText: text,
                                                attachments: prompt.kind.attachments ?? [])
                }
            } : nil,
            onSwitchAccount: onSwitchAccount
        )
    }

    /// Whether something happened after the failure `item`: a newer message, or a newer run (a
    /// retry, which adds no message).
    nonisolated static func handledSince(_ item: TurnItem, in items: [TurnItem]) -> Bool {
        items.contains {
            $0.ordinal > item.ordinal
                && ($0.kind.type == "user_message" || (!$0.runId.isEmpty && $0.runId != item.runId))
        }
    }

    static func fallbackName(_ id: String) -> String {
        let l = id.lowercased()
        if l.contains("claude") { return "Claude" }
        if l.contains("codex") { return "Codex" }
        return id.prefix(1).uppercased() + id.dropFirst()
    }
}

/// The failure row itself (no store): see the header comment.
public struct TimelineFailureRow: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.openURL) private var openURL
    let item: TurnItem
    let providerName: String?
    let modelId: String?
    let repeatCount: Int
    let onRetry: (() -> Void)?
    let onSwitchAccount: (() -> Void)?
    @State private var showDetails = false
    @State private var copied = false

    /// `detailsOpen`: starts with "Details" open (proof renders).
    public init(item: TurnItem, providerName: String?, modelId: String? = nil, repeatCount: Int = 1,
                onRetry: (() -> Void)? = nil, onSwitchAccount: (() -> Void)? = nil, detailsOpen: Bool = false) {
        self.item = item
        self.providerName = providerName
        self.modelId = modelId
        self.repeatCount = repeatCount
        self.onRetry = onRetry
        self.onSwitchAccount = onSwitchAccount
        _showDetails = State(initialValue: detailsOpen)
    }

    #if os(iOS)
    private let textSize: CGFloat = 14
    #else
    private let textSize: CGFloat = 13
    #endif

    private var code: String { item.kind.code ?? "" }
    private var isUsageLimit: Bool { code == "usage_limit" }
    /// A daemon restart stopped the turn: not the agent's failure.
    private var isRestart: Bool { code == RestartResume.code }
    private var name: String { providerName ?? "The agent" }
    private var date: Date { Date(timeIntervalSince1970: TimeInterval(item.createdAtMs) / 1000) }

    /// "couldn't respond" or "usage limit reached".
    var title: String {
        if isRestart { return "Interrupted by restart" }
        return isUsageLimit ? "\(name) usage limit reached" : "\(name) couldn't respond"
    }

    /// The reason after the title: the daemon's plain message, or when the limit resets.
    var reason: String {
        if isUsageLimit {
            guard let ms = item.kind.resetAtMs, ms > 0 else { return "Try again later." }
            let reset = Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
            return "Resets \(reset.formatted(date: .omitted, time: .shortened))."
        }
        let m = (item.kind.message ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return m.isEmpty ? "It stopped without giving a reason." : m
    }

    /// Switching account or model helps for these causes (sign-in, limits, unknown model).
    static func suggestsSwitch(code: String) -> Bool {
        ["auth", "usage_limit", "rate_limit", "overloaded", "model_not_found", "unauthorized", "forbidden", "quota",
         "subscription_sharing_usage_limit_exceeded"].contains(code)
    }

    /// Muted amber: a failure is worth a look, not an alarm.
    private var glyphTint: Color {
        scheme == .dark ? Color(red: 0.86, green: 0.66, blue: 0.38) : Color(red: 0.66, green: 0.42, blue: 0.08)
    }

    /// Everything "Details" shows and copies.
    var details: String {
        var lines = ["\(title): \(reason)"]
        if repeatCount > 1 { lines.append("Happened \(repeatCount) times in a row.") }
        lines.append("")
        if let d = item.kind.detail?.trimmingCharacters(in: .whitespacesAndNewlines), !d.isEmpty {
            lines.append(d)
            lines.append("")
        }
        lines.append("Provider: \(item.kind.providerInstanceId ?? providerName ?? "unknown")")
        if let modelId, !modelId.isEmpty, item.kind.detail?.contains("Model: ") != true { lines.append("Model: \(modelId)") }
        if !code.isEmpty { lines.append("Code: \(code)") }
        lines.append("Thread: \(item.threadId)")
        if !item.runId.isEmpty { lines.append("Run: \(item.runId)") }
        lines.append("Time: \(date.formatted(.iso8601))")
        return lines.joined(separator: "\n")
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            #if os(iOS)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                glyph
                VStack(alignment: .leading, spacing: 4) {
                    sentence.lineLimit(showDetails ? nil : 3)
                    HStack(spacing: 14) {
                        meta
                        Spacer(minLength: 0)
                        actions
                    }
                }
            }
            #else
            // The reason is the point of the row: up to two lines before "Details" shows it all.
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                glyph
                sentence
                    .lineLimit(showDetails ? nil : 2)
                    .truncationMode(.tail)
                    .help("\(title): \(reason)")
                    .frame(maxWidth: .infinity, alignment: .leading)
                meta
                actions
            }
            #endif
            if showDetails { detailsBox.transition(.opacity) }
        }
        .padding(.horizontal, 2)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(title): \(reason)\(repeatCount > 1 ? ", \(repeatCount) times" : "")")
        .accessibilityIdentifier("timeline-failure-row")
    }

    /// T3 WorkLogLine icon slot: 24 pt, glyph one point under the text size.
    private var glyph: some View {
        Image(systemName: isRestart ? "arrow.clockwise" : isUsageLimit ? "clock" : "exclamationmark.triangle")
            .font(.system(size: textSize - 1, weight: .regular))
            .foregroundStyle(glyphTint)
            .frame(width: 24, height: 18)
            .accessibilityHidden(true)
    }

    private var sentence: some View {
        (Text(title).foregroundStyle(.primary.opacity(0.85))
            + Text(": ").foregroundStyle(.secondary)
            + Text(reason).foregroundStyle(.secondary))
            .font(.system(size: textSize))
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: showDetails)
    }

    /// "3 times · 5 min ago".
    private var meta: some View {
        TimelineView(.periodic(from: .now, by: 60)) { _ in
            HStack(spacing: 4) {
                if repeatCount > 1 {
                    Text("\(repeatCount) times")
                    Text("·").accessibilityHidden(true)
                }
                Text(Self.relative(date))
            }
            .font(.system(size: textSize - 1.5))
            .foregroundStyle(.tertiary)
            .lineLimit(1)
            .fixedSize()
            .help(date.formatted(date: .abbreviated, time: .shortened))
        }
    }

    private var actions: some View {
        HStack(spacing: 12) {
            if let onRetry {
                FailureRowAction(title: "Retry", size: textSize - 1, action: onRetry)
                    .help(isRestart ? "Resume \(name)'s session where it stopped" : "Send the same message again to \(name)")
            }
            if let onSwitchAccount, Self.suggestsSwitch(code: code) {
                FailureRowAction(title: "Switch account", size: textSize - 1, action: onSwitchAccount)
            }
            if let raw = item.kind.verificationUrl, let url = URL(string: raw) {
                FailureRowAction(title: "Verify account", size: textSize - 1) { openURL(url) }
            }
            FailureRowAction(title: "Details", size: textSize - 1, chevron: showDetails ? .open : .closed) {
                withAnimation(.easeOut(duration: 0.16)) { showDetails.toggle() }
            }
            .accessibilityLabel(showDetails ? "Hide details" : "Show details")
        }
        .fixedSize()
    }

    private var detailsBox: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(details)
                .font(.system(size: textSize - 2, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            FailureRowAction(title: copied ? "Copied" : "Copy details", size: textSize - 1.5) { copy() }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(scheme == .dark ? Color.white.opacity(0.04) : Color.black.opacity(0.035)))
        .padding(.leading, 30)
    }

    private func copy() {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(details, forType: .string)
        #else
        UIPasteboard.general.string = details
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        #endif
        copied = true
        Task { try? await Task.sleep(for: .seconds(1.6)); copied = false }
    }

    /// "now", "5 min ago", "2 hr ago", "Dec 14".
    static func relative(_ date: Date, now: Date = .now) -> String {
        let s = now.timeIntervalSince(date)
        if s < 60 { return "now" }
        if s < 3600 { return "\(Int(s / 60)) min ago" }
        if s < 86_400 { return "\(Int(s / 3600)) hr ago" }
        return date.formatted(.dateTime.month(.abbreviated).day())
    }
}

/// A quiet text action of the row: secondary text that brightens on hover.
private struct FailureRowAction: View {
    enum Chevron { case open, closed }
    let title: String
    let size: CGFloat
    var chevron: Chevron?
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Text(title)
                if let chevron {
                    Image(systemName: "chevron.right")
                        .font(.system(size: size - 4, weight: .semibold))
                        .rotationEffect(.degrees(chevron == .open ? 90 : 0))
                }
            }
            .font(.system(size: size, weight: .medium))
            .foregroundStyle(hover ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
            #if os(iOS)
            .frame(minHeight: 30)
            #endif
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        #if os(macOS)
        .onHover { hover = $0 }
        #endif
    }
}
