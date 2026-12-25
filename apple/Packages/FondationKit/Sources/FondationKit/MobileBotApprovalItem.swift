#if os(iOS)
import SwiftUI
import FondationWidgetCore

// [bots] Design v4 on iPhone: an approval card of a bot's home thread, drawn in the thread (no bottom
// sheet). Open: ApprovalCard ([CORE-1]) with the bot's words, "Not now" (deny), "Allow"
// (approve_session) and the More menu. Answered: one gray line ("Allowed for this session · Open
// TextEdit"), and under the card that took the second Allow for the same app, "TextEdit approved
// twice. Always allow".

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
            ApprovalCard(
                subject: .bot,
                bot: bot,
                requestId: reqId,
                message: message,
                command: BotApprovalCardText.action(item, message: message),
                newAppLine: bot.flatMap { BotApprovalCardText.newAppLine(item, bot: $0) },
                appName: newApp.map(BotAppName.displayName),
                previewPath: item.kind.previewPath,
                previewTarget: item.kind.previewTarget,
                disabled: responding || !canOperate,
                footnote: canOperate ? nil : ApprovalWords.cannotRespond
            ) { respond(reqId, $0) }
            // An answer that did not land gives the buttons back after a while.
            .task(id: responding) {
                guard responding else { return }
                try? await Task.sleep(for: .seconds(15))
                if !Task.isCancelled { responding = false }
            }
            .padding(.vertical, 4)
            .e2eMarker("fd.approval.card", value: reqId)
        } else {
            VStack(alignment: .leading, spacing: 2) {
                trace
                offer
            }
        }
    }

    /// The card's app when the bot may not use it yet ("Always allow <App>" in the menu).
    private var newApp: String? {
        guard let bot, let app = BotApprovalCardText.targetApp(item), !BotApprovalCardText.isAllowed(app, bot: bot) else { return nil }
        return app
    }

    private var message: String {
        guard let page = store?.currentPage, page.thread.id == item.threadId else { return BotApprovalCardText.fallback(item) }
        return BotApprovalCardText.message(for: item, in: page.items)
    }

    private var trace: some View {
        ApprovalTraceLine(decision: item.kind.decision, action: BotApprovalCardText.fallback(item), requestId: item.kind.requestId, fontSize: 13)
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
                    Text("Could not add \(name). Try again.").textFont(12).foregroundStyle(MThread.secondaryFg(scheme))
                }
            }
        }
    }

    private func respond(_ reqId: String, _ answer: ApprovalAnswer) {
        guard !responding else { return }
        responding = true
        callbacks.onApprove(reqId, answer.scope.mode, answer.feedback)
        guard answer.scope == .session, let bot, let app = BotApprovalCardText.targetApp(item) else { return }
        if answer.verb == .alwaysAllowApp {
            allow(app, bot: bot)
            return
        }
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
