#if os(iOS)
import SwiftUI

// [bots] Design v4 on iPhone: an approval card of a bot's home thread, drawn in the thread (no bottom
// sheet). Open: BotApprovalCard with the bot's words, "Not now" (deny) and "Go" (approve_session).
// Answered: one gray line ("Approved for this session · Open TextEdit"), and under the card that
// took the second Go for the same app, "TextEdit approved twice. Always allow".

struct MobileBotApprovalItem: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.timelineStore) private var store
    @Environment(\.timelineCanOperateThread) private var canOperate
    let item: TurnItem
    let callbacks: TurnItemCallbacks
    let botId: String
    @State private var responding = false
    @State private var allowing = false
    @State private var allowFailed = false
    /// Bumped after a Go is counted, so the offer line reads the count again.
    @State private var counted = 0

    private var bot: Bot? { store?.bots.first { $0.id == botId } }
    private var counter: BotGoCounter { BotGoCounter() }

    var body: some View {
        let live = MobileThreadCards.isLive(item, store)
        if item.kind.decision == nil, let reqId = item.kind.requestId, live {
            BotApprovalCard(
                message: message,
                newAppLine: bot.flatMap { BotApprovalCardText.newAppLine(item, bot: $0) },
                previewPath: item.kind.previewPath,
                previewTarget: item.kind.previewTarget,
                disabled: responding || !canOperate,
                footnote: canOperate ? nil : "This connection cannot respond to approvals.",
                onNotNow: { respond(reqId, go: false) },
                onGo: { respond(reqId, go: true) }
            )
            // An answer that did not land gives the buttons back after a while.
            .task(id: responding) {
                guard responding else { return }
                try? await Task.sleep(for: .seconds(15))
                if !Task.isCancelled { responding = false }
            }
            .padding(.vertical, 4)
            .accessibilityIdentifier("fd.approval.card")
            .accessibilityValue(reqId)
        } else {
            VStack(alignment: .leading, spacing: 2) {
                trace
                offer
            }
        }
    }

    private var message: String {
        guard let page = store?.currentPage, page.thread.id == item.threadId else { return BotApprovalCardText.fallback(item) }
        return BotApprovalCardText.message(for: item, in: page.items)
    }

    private var trace: some View {
        HStack(spacing: 4) {
            Text(BotApprovalText.decisionLabel(item.kind.decision))
                .foregroundStyle(MT3.secondaryFg(scheme))
            Text("· \(BotApprovalCardText.fallback(item))")
                .foregroundStyle(MT3.secondaryFg(scheme).opacity(0.75))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .font(.system(size: 13))
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("fd.approval.decision")
        .accessibilityValue(decisionValue)
    }

    /// E2E contract (scripts/e2e-user/CONTRACT.md): the daemon's decision string.
    private var decisionValue: String {
        switch item.kind.decision {
        case .approveOnce: "approve_once"
        case .approveSession: "approve_session"
        case .deny: "decline"
        case nil: ""
        }
    }

    @ViewBuilder
    private var offer: some View {
        let _ = counted
        if item.kind.decision == .approveSession, let reqId = item.kind.requestId, let bot,
           let app = BotApprovalCardText.targetApp(item),
           counter.offers(botId: bot.id, bundleId: app, requestId: reqId, alreadyAllowed: BotApprovalCardText.isAllowed(app, bot: bot)) {
            let name = BotAppName.displayName(app)
            VStack(alignment: .leading, spacing: 2) {
                BotAlwaysAllowLine(appName: name, busy: allowing) { allow(app, bot: bot) }
                if allowFailed {
                    Text("Could not add \(name). Try again.").font(.system(size: 12)).foregroundStyle(MT3.secondaryFg(scheme))
                }
            }
        }
    }

    private func respond(_ reqId: String, go: Bool) {
        guard !responding else { return }
        responding = true
        callbacks.onApprove(reqId, go ? "session" : "deny", nil)
        guard go, let bot, let app = BotApprovalCardText.targetApp(item) else { return }
        counter.recordGo(botId: bot.id, bundleId: app, requestId: reqId, alreadyAllowed: BotApprovalCardText.isAllowed(app, bot: bot))
        counted += 1
    }

    private func allow(_ app: String, bot: Bot) {
        guard let store, !allowing else { return }
        allowing = true
        allowFailed = false
        Task {
            if await store.allowBotApp(bot.id, bundleId: app) == nil {
                counter.reset(botId: bot.id, bundleId: app)
            } else {
                allowFailed = true
            }
            counted += 1
            allowing = false
        }
    }
}
#endif
