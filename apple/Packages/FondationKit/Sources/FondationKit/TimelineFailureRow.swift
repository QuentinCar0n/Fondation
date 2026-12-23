import SwiftUI

// Failed turn in the feed, human first ([THR-2], design review 2026-12-18): a 24 pt icon slot with
// a muted warning glyph, a clear title from the daemon's code (HumanErrors), the cause in one line,
// then Retry as a small prominent button and "Details", which opens the raw text (JSON body, exit
// code, stderr tail) in a monospaced box with Copy (FErrorParts.swift, shared with FInlineError).
// No card, no border. Consecutive identical failures show once, with a count.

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
    @Environment(\.timelineCanOperateThread) private var canOperate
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
        // Paused on this limit: UsageLimitCard, above the composer, says it and holds every action.
        let shownByCard = item.kind.code == "usage_limit" && page?.thread.runState.isPausedLimit == true
            && !Self.handledSince(item, in: items)
        // Retry runs the same message again on the same account, while nothing newer was sent
        // and nothing runs. A retry adds no user message: a newer run (another run id after this
        // row) also means it was already retried.
        let prompt = items.last { $0.kind.type == "user_message" && $0.kind.isSteer != true && $0.ordinal < item.ordinal }
        let answeredSince = Self.handledSince(item, in: items)
        let sameAccount = providerId == nil || current == nil || providerId == current
        // A restart's row resumes the agent's session instead of sending the message again.
        let restart = item.kind.code == RestartResume.code
        let canRetry = (restart || (prompt?.kind.text?.isEmpty == false && sameAccount)) && !answeredSince
            && page?.thread.runState.isWorking != true && store != nil && canOperate
        if !shownByCard {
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
    @ScaledMetric(relativeTo: .subheadline) private var textSize: CGFloat = 14
    @ScaledMetric(relativeTo: .headline) private var titleSize: CGFloat = 15
    @Environment(\.dynamicTypeSize) private var typeSize
    private var stacked: Bool { typeSize.isAccessibilitySize }
    #else
    private let textSize: CGFloat = 13
    private let titleSize: CGFloat = 14
    private let stacked = false
    #endif

    private var code: String { item.kind.code ?? "" }
    private var isUsageLimit: Bool { code == "usage_limit" }
    /// A daemon restart stopped the turn: not the agent's failure.
    private var isRestart: Bool { code == RestartResume.code }
    private var name: String { HumanErrors.shortName(providerName) }
    private var date: Date { Date(timeIntervalSince1970: TimeInterval(item.createdAtMs) / 1000) }

    /// Title, cause and raw text from the daemon's code and message.
    var human: HumanError {
        HumanErrors.describe(code: code, message: item.kind.message, detail: item.kind.detail, agent: providerName)
    }

    /// "Sign in to Claude", "Replay couldn't respond", "Interrupted by restart".
    var title: String { human.title }

    /// The cause in one line: the daemon's plain message, a JSON body's message, or when the limit resets.
    var reason: String {
        if isUsageLimit {
            guard let ms = item.kind.resetAtMs, ms > 0 else { return "Try again later." }
            let reset = Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
            return "Resets \(TimestampFormat.current.time(reset))."
        }
        return human.cause
    }

    /// Switching account or model helps for these causes (sign-in, limits, unknown model, an
    /// account that no longer exists).
    static func suggestsSwitch(code: String) -> Bool {
        ["auth", "provider_auth", "usage_limit", "rate_limit", "overloaded", "model_not_found", "unauthorized",
         "forbidden", "quota", "subscription_sharing_usage_limit_exceeded", "provider_not_found",
         "account_not_found"].contains(code)
    }

    /// Muted amber: a failure is worth a look, not an alarm.
    private var glyphTint: Color {
        scheme == .dark ? Color(red: 0.86, green: 0.66, blue: 0.38) : Color(red: 0.66, green: 0.42, blue: 0.08)
    }

    /// Everything "Details" shows and copies: the summary, then the raw text, then the context.
    var details: String {
        var lines = ["\(title): \(reason)"]
        if repeatCount > 1 { lines.append("Happened \(repeatCount) times in a row.") }
        lines.append("")
        if let raw = human.details {
            lines.append(raw)
            lines.append("")
        }
        lines.append("Provider: \(item.kind.providerInstanceId ?? providerName ?? "unknown")")
        if let modelId, !modelId.isEmpty, item.kind.detail?.contains("Model: ") != true { lines.append("Model: \(modelId)") }
        if !code.isEmpty { lines.append("Code: \(code)") }
        lines.append("Chat: \(item.threadId)")
        if !item.runId.isEmpty { lines.append("Run: \(item.runId)") }
        lines.append("Time: \(date.formatted(.iso8601))")
        return lines.joined(separator: "\n")
    }

    public var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            glyph
            VStack(alignment: .leading, spacing: 4) {
                let header = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                                     : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8))
                header {
                    Text(title)
                        .font(.system(size: titleSize, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(stacked ? nil : 2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    meta
                }
                Text(reason)
                    .font(.system(size: textSize))
                    .foregroundStyle(.secondary)
                    #if os(iOS)
                    .fixedSize(horizontal: false, vertical: true)
                    #else
                    .lineLimit(showDetails ? nil : 1)
                    #endif
                    .truncationMode(.tail)
                    .textSelection(.enabled)
                    #if os(macOS)
                    .help(reason)
                    #endif
                actions.padding(.top, 2)
                if showDetails {
                    FErrorDetailsBox(details)
                        .padding(.top, 2)
                        .transition(.opacity)
                }
            }
        }
        .padding(.horizontal, 2)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(title): \(reason)\(repeatCount > 1 ? ", \(repeatCount) times" : "")")
        .accessibilityIdentifier("timeline-failure-row")
    }

    /// WorkLogLine icon slot: 24 pt, glyph one point under the title size.
    private var glyph: some View {
        Image(systemName: isRestart ? "arrow.clockwise" : isUsageLimit ? "clock" : "exclamationmark.triangle")
            .font(.system(size: min(titleSize - 1, 17), weight: .regular))
            .foregroundStyle(glyphTint)
            .frame(width: 24, height: 18)
            .accessibilityHidden(true)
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
            .foregroundStyle(.secondary)
            .lineLimit(stacked ? nil : 1)
            .fixedSize(horizontal: !stacked, vertical: true)
            .help(TimestampFormat.current.dayTime(date))
        }
    }

    /// Retry first, as a button; the other ways out stay quiet.
    private var actions: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { actionButtons }
            VStack(alignment: .leading, spacing: 8) { actionButtons }
        }
    }

    @ViewBuilder private var actionButtons: some View {
        if let onRetry {
            FErrorRetryButton(action: onRetry)
                .help(isRestart ? "Resume \(name)'s session where it stopped" : "Send the same message again to \(name)")
        }
        if let onSwitchAccount, Self.suggestsSwitch(code: code) {
            FailureRowAction(title: "Switch account", size: textSize - 1, action: onSwitchAccount)
        }
        if let raw = item.kind.verificationUrl, let url = URL(string: raw) {
            FailureRowAction(title: "Verify account", size: textSize - 1) { openURL(url) }
        }
        FErrorDetailsToggle(open: $showDetails)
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
            .frame(minHeight: 44)
            #endif
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        #if os(macOS)
        .onHover { hover = $0 }
        #endif
    }
}
