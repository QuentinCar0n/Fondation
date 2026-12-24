import SwiftUI

// A chat paused on a usage limit, Mac and iOS: one row at the top of the message field says it, once,
// with one main button; every other way out is in the "..." menu. A chat with no message field (a
// subagent, a read-only chat) shows the same row on its own surface. While it shows, the failure row
// of the feed stays out (`TimelineFailureItemRow`): it said the same limit with other words and buttons.

/// What the row says and offers. Pure, covered by tests.
public struct UsageLimitPlan: Equatable, Sendable {
    public enum Action: Equatable, Sendable, Hashable {
        /// Goes on with another account of the same provider.
        case continueWith(id: String, label: String)
        /// The limit is over: the agent goes on.
        case resumeNow
        /// Sends the same message again without waiting for the reset.
        case retryNow
        case resumeAtReset, cancelAutoResume
        case snoozeUntilReset, wakeNow

        public var title: String {
            switch self {
            case .continueWith(_, let label): "Use \(label)"
            case .resumeNow: "Resume now"
            case .retryNow: "Retry now"
            case .resumeAtReset: "Resume at reset"
            case .cancelAutoResume: "Cancel auto-resume"
            case .snoozeUntilReset: "Snooze until reset"
            case .wakeNow: "Wake now"
            }
        }
    }

    public let title: String
    /// When the chat can go on; nil once the limit is over (the button says the rest).
    public let detail: String?
    public let primary: Action?
    public let menu: [Action]

    public init(resetAt: Date?, autoResume: Bool, snoozedUntil: Date?, accounts: [ProviderAccount], now: Date = .now,
                time: (Date) -> String = UsageLimitPlan.time) {
        let passed = resetAt.map { $0 <= now } ?? true
        let auto = autoResume && !passed
        title = passed && resetAt != nil ? "Usage limit over" : "Usage limit"
        detail = resetAt.map { passed ? nil : "\(auto ? "Resumes" : "Resets") \(time($0))" } ?? "Reset time unknown"
        var actions: [Action] = accounts.map { .continueWith(id: $0.id, label: $0.label) }
        if passed {
            actions.append(.resumeNow)
        } else {
            if !auto { actions.append(.resumeAtReset) }
            actions.append(.retryNow)
            if auto { actions.append(.cancelAutoResume) }
            actions.append((snoozedUntil ?? .distantPast) > now ? .wakeNow : .snoozeUntilReset)
        }
        // Already set to resume, with no other account: nothing to do, so no main button.
        primary = actions.first == .retryNow ? nil : actions.first
        menu = primary == nil ? actions : Array(actions.dropFirst())
    }

    /// "at 3:45 PM" today, else "Dec 13 at 3:45 PM".
    public static func time(_ d: Date) -> String {
        Calendar.current.isDateInToday(d) ? "at \(TimestampFormat.current.time(d))" : dayAndTime(d)
    }

    /// The notices of a limit (banner, system notification, history): "Usage limit until 3:45 PM".
    /// Without a reset still to come: "Usage limit reached". The Mac's push says the same
    /// (`mobile_push.rs`, `limit_status`).
    public static func notice(resetAt: Date?, now: Date = .now) -> String {
        guard let resetAt, resetAt > now else { return "Usage limit reached" }
        let today = Calendar.current.isDate(resetAt, inSameDayAs: now)
        return "Usage limit until \(today ? TimestampFormat.current.time(resetAt) : dayAndTime(resetAt))"
    }

    private static func dayAndTime(_ d: Date) -> String {
        "\(d.formatted(.dateTime.month(.abbreviated).day())) at \(TimestampFormat.current.time(d))"
    }
}

public struct UsageLimitCard: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.timelineCanOperateThread) private var canOperate
    let store: FondationStoreViewModel
    let thread: ThreadSummary
    /// At the top of the message field: no surface of its own, a line under it.
    let attached: Bool
    let onManageAccounts: (() -> Void)?
    @State private var showDetails = false
    @State private var error: String?
    @State private var busy = false

    public init(store: FondationStoreViewModel, thread: ThreadSummary, attached: Bool, onManageAccounts: (() -> Void)? = nil) {
        self.store = store
        self.thread = thread
        self.attached = attached
        self.onManageAccounts = onManageAccounts
    }

    public var body: some View {
        TimelineView(.periodic(from: .now, by: 15)) { context in
            content(plan(now: context.date))
        }
        // Accounts added since launch (another device, Settings) are offered too.
        .task(id: thread.id) { await store.refreshProviderAccounts() }
    }

    private func plan(now: Date) -> UsageLimitPlan {
        func date(_ ms: Int64?) -> Date? { ms.map { Date(timeIntervalSince1970: Double($0) / 1000) } }
        let offers = ContinueOptions.showsOffers(limitAction: store.settings?.limitAction ?? "offer")
        return UsageLimitPlan(
            resetAt: date(thread.runState.resetAtMs), autoResume: thread.runState.autoResume == true,
            snoozedUntil: date(thread.snoozedUntilMs),
            accounts: offers ? ContinueOptions.accounts(threadInstance: thread.providerInstanceId, accounts: store.providerAccounts, now: now) : [],
            now: now)
    }

    @ViewBuilder private func content(_ plan: UsageLimitPlan) -> some View {
        let shape = RoundedRectangle(cornerRadius: ApprovalMetrics.radius, style: .continuous)
        if attached {
            VStack(spacing: 0) {
                row(plan)
                Rectangle().fill(FStyle.newComposerBorder(scheme)).frame(height: 1)
            }
        } else {
            row(plan)
                .background(FStyle.canvas(scheme), in: shape)
                .overlay(shape.strokeBorder(FStyle.divider(scheme), lineWidth: 1))
        }
    }

    private func row(_ plan: UsageLimitPlan) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            // One row; the button goes under the text when both do not fit (large text, a long name).
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 0) {
                    message(plan).lineLimit(1)
                    Spacer(minLength: 8)
                    if canOperate { buttons(plan) }
                }
                VStack(alignment: .leading, spacing: 4) {
                    message(plan).fixedSize(horizontal: false, vertical: true)
                    if canOperate {
                        HStack(spacing: 0) {
                            buttons(plan)
                            Spacer(minLength: 0)
                        }
                    }
                }
            }
            if let error {
                Text(error).textFont(.style(.callout)).foregroundStyle(FStyle.stop)
            }
            if showDetails, let details {
                FErrorDetailsBox(details)
            }
        }
        .padding(.leading, attached ? 16 : ApprovalMetrics.padding)
        .padding(.trailing, Self.trailing)
        .padding(.vertical, typeSize.isAccessibilitySize ? 12 : Self.vertical)
        .frame(maxWidth: .infinity, alignment: .leading)
        // Never squeezed by the field under it: with large text the button ran over the words.
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fd.limit.card")
    }

    #if os(iOS)
    // The controls are 44 pt tall and wide: they bring their own margin.
    private static let symbolSize: CGFloat = 17
    private static let trailing: CGFloat = 4
    private static let vertical: CGFloat = 6
    #else
    private static let symbolSize: CGFloat = 13
    private static let trailing: CGFloat = 8
    private static let vertical: CGFloat = 8
    #endif

    private func message(_ plan: UsageLimitPlan) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "clock")
                .glyphFont(Self.symbolSize)
                .foregroundStyle(FStatus.needsYouColor)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(plan.title).textFont(ApprovalMetrics.headline).foregroundStyle(FStyle.textStrong(scheme))
                if let detail = plan.detail {
                    Text(detail).textFont(ApprovalMetrics.subtitle).monospacedDigit().foregroundStyle(FStyle.fgMuted(scheme))
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func buttons(_ plan: UsageLimitPlan) -> some View {
        if let primary = plan.primary {
            primaryButton(primary)
                .disabled(busy)
                .accessibilityIdentifier(Self.identifier(primary))
        }
        Menu {
            ForEach(plan.menu, id: \.self) { a in
                Button(a.title) { run(a) }.accessibilityIdentifier(Self.identifier(a))
            }
            Divider()
            if let onManageAccounts { Button("Manage accounts…", action: onManageAccounts) }
            if details != nil { Button(showDetails ? "Hide details" : "Details") { showDetails.toggle() } }
        } label: {
            Image(systemName: "ellipsis").glyphFont(Self.symbolSize)
                #if os(iOS)
                .frame(width: 44, height: 44)
                #else
                .frame(width: 28, height: 24)
                .padding(.leading, 6)
                #endif
                .contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .foregroundStyle(FStyle.fgMuted(scheme))
        .accessibilityLabel("More options")
        .accessibilityIdentifier("fd.limit.more")
    }

    @ViewBuilder private func primaryButton(_ action: UsageLimitPlan.Action) -> some View {
        #if os(iOS)
        // A 34 pt pill in a 44 pt target.
        let fill = AccentMath.controlFill(FStyle.accentHex(scheme), on: AccentMath.pageBackground(dark: scheme == .dark))
        Button { run(action) } label: {
            Text(action.title)
                .textFont(ApprovalMetrics.headline)
                .lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
                .multilineTextAlignment(.center)
                .foregroundStyle(FStyle.hex(AccentMath.bestOn(fill)))
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(FStyle.hex(fill), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                .opacity(busy ? 0.5 : 1)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        #else
        FErrorRetryButton(action.title) { run(action) }
        #endif
    }

    static func identifier(_ a: UsageLimitPlan.Action) -> String {
        switch a {
        case .continueWith(let id, _): "fd.limit.continueWith.\(id)"
        case .resumeNow: "fd.limit.resumeNow"
        case .retryNow: "fd.limit.retryNow"
        case .resumeAtReset: "fd.limit.resumeAtReset"
        case .cancelAutoResume: "fd.limit.cancelAutoResume"
        case .snoozeUntilReset: "fd.limit.snooze"
        case .wakeNow: "fd.limit.wake"
        }
    }

    private var page: TimelinePage? { store.currentPage.flatMap { $0.thread.id == thread.id ? $0 : nil } }

    /// The provider's own words, from the failure the feed leaves out.
    private var details: String? {
        guard let item = page?.items.last(where: { $0.kind.type == "error" && $0.kind.code == "usage_limit" }) else { return nil }
        let provider = store.providers.first { $0.instanceId == (item.kind.providerInstanceId ?? thread.providerInstanceId) }
        return TimelineFailureRow(item: item, providerName: provider?.label, modelId: thread.modelId).details
    }

    private func run(_ action: UsageLimitPlan.Action) {
        error = nil
        busy = true
        let id = thread.id
        Task { @MainActor in
            defer { busy = false }
            switch action {
            case .continueWith(let account, let label):
                do {
                    try await store.continueThread(threadId: id, accountId: account)
                    await store.refreshShell()
                } catch { self.error = "Could not switch to \(label)." }
            case .resumeNow:
                await store.sendTurn(text: "Continue", threadId: id)
            case .retryNow:
                let prompt = page?.items.last { $0.kind.type == "user_message" && $0.kind.isSteer != true }
                await store.retryFailedTurn(threadId: id, fallbackText: prompt?.kind.text ?? "Continue",
                                            attachments: prompt?.kind.attachments ?? [])
            case .resumeAtReset, .cancelAutoResume:
                if await !store.setAutoResume(threadId: id, action == .resumeAtReset) { error = "Could not change auto-resume." }
            case .snoozeUntilReset:
                guard let ms = thread.runState.resetAtMs else { return }
                await store.snoozeThread(id, until: Date(timeIntervalSince1970: Double(ms) / 1000))
            case .wakeNow:
                await store.snoozeThread(id, until: nil)
            }
        }
    }
}
