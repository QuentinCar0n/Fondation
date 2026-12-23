import SwiftUI

// A chat paused on a usage limit, Mac and iOS: one card above the composer says it, once, with one
// main button; every other way out is in the "..." menu. While it shows, the failure row of the
// feed stays out (`TimelineFailureItemRow`): it said the same limit with other words and buttons.

/// What the card says and offers. Pure, covered by tests.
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
            case .continueWith(_, let label): "Continue with \(label)"
            case .resumeNow: "Resume now"
            case .retryNow: "Retry now"
            case .resumeAtReset: "Resume at reset"
            case .cancelAutoResume: "Cancel auto-resume"
            case .snoozeUntilReset: "Snooze until reset"
            case .wakeNow: "Wake now"
            }
        }
    }

    public let message: String
    public let primary: Action?
    public let menu: [Action]

    public init(resetAt: Date?, autoResume: Bool, snoozedUntil: Date?, accounts: [ProviderAccount], now: Date = .now,
                time: (Date) -> String = UsageLimitPlan.time) {
        let passed = resetAt.map { $0 <= now } ?? true
        let auto = autoResume && !passed
        if let resetAt {
            message = passed ? "The usage limit reset \(time(resetAt))."
                : "Usage limit reached. \(auto ? "Resumes" : "Resets") \(time(resetAt))."
        } else {
            message = "Usage limit reached. Reset time unknown."
        }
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
        let hour = TimestampFormat.current.time(d)
        if Calendar.current.isDateInToday(d) { return "at \(hour)" }
        return "\(d.formatted(.dateTime.month(.abbreviated).day())) at \(hour)"
    }
}

public struct UsageLimitCard: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.timelineCanOperateThread) private var canOperate
    let store: FondationStoreViewModel
    let thread: ThreadSummary
    let onManageAccounts: (() -> Void)?
    @State private var showDetails = false
    @State private var error: String?

    public init(store: FondationStoreViewModel, thread: ThreadSummary, onManageAccounts: (() -> Void)? = nil) {
        self.store = store
        self.thread = thread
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

    private func content(_ plan: UsageLimitPlan) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    message(plan).lineLimit(1).fixedSize()
                    Spacer(minLength: 8)
                    if canOperate { buttons(plan) }
                }
                VStack(alignment: .leading, spacing: 8) {
                    message(plan).fixedSize(horizontal: false, vertical: true)
                    if canOperate { HStack(spacing: 8) { buttons(plan) } }
                }
            }
            if let error {
                Text(error).font(.callout).foregroundStyle(FStyle.stop)
            }
            if showDetails, let details {
                FErrorDetailsBox(details)
            }
        }
        .padding(ApprovalMetrics.padding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(FStyle.canvas(scheme), in: RoundedRectangle(cornerRadius: ApprovalMetrics.radius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: ApprovalMetrics.radius, style: .continuous).strokeBorder(FStyle.divider(scheme), lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fd.limit.card")
    }

    private func message(_ plan: UsageLimitPlan) -> some View {
        Label {
            Text(plan.message).foregroundStyle(FStyle.textStrong(scheme))
        } icon: {
            Image(systemName: "clock").foregroundStyle(FStatus.needsYouColor)
        }
        .font(.subheadline)
    }

    @ViewBuilder private func buttons(_ plan: UsageLimitPlan) -> some View {
        if let primary = plan.primary {
            FErrorRetryButton(primary.title) { run(primary) }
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
            Image(systemName: "ellipsis").font(.body)
                #if os(iOS)
                .frame(width: 44, height: 44)
                #else
                .frame(width: 28, height: 24)
                #endif
                .contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .foregroundStyle(FStyle.fgMuted(scheme))
        .accessibilityLabel("More options")
        .accessibilityIdentifier("fd.limit.more")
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
        let id = thread.id
        Task { @MainActor in
            switch action {
            case .continueWith(let account, let label):
                do {
                    try await store.continueThread(threadId: id, accountId: account)
                    await store.refreshShell()
                } catch { self.error = "Could not continue with \(label)." }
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
