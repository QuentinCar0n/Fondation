import SwiftUI
import FondationWidgetCore

/// Décision d'une `approval_request` (serde : "approve_once", "approve_session", "approve_always", {"deny":{"feedback":…}}).
public enum ApprovalDecisionValue: Codable, Sendable, Equatable {
    case approveOnce
    case approveSession
    /// Only on a saved password card (`secapr_`, #2).
    case approveAlways
    case deny(feedback: String?)

    private struct DenyBody: Codable { let feedback: String? }
    private enum Keys: String, CodingKey { case deny }

    public init(from decoder: Decoder) throws {
        if let s = try? decoder.singleValueContainer().decode(String.self) {
            switch s {
            case "approve_session": self = .approveSession
            case "approve_always": self = .approveAlways
            case "deny": self = .deny(feedback: nil)
            default: self = .approveOnce
            }
            return
        }
        let c = try decoder.container(keyedBy: Keys.self)
        self = .deny(feedback: try c.decodeIfPresent(DenyBody.self, forKey: .deny)?.feedback)
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case .approveOnce: var c = encoder.singleValueContainer(); try c.encode("approve_once")
        case .approveSession: var c = encoder.singleValueContainer(); try c.encode("approve_session")
        case .approveAlways: var c = encoder.singleValueContainer(); try c.encode("approve_always")
        case .deny(let fb):
            var c = encoder.container(keyedBy: Keys.self)
            try c.encode(DenyBody(feedback: fb), forKey: .deny)
        }
    }
}

private struct TimelineBotPanelRequestIdsKey: EnvironmentKey {
    static let defaultValue: Set<String>? = nil
}

public extension EnvironmentValues {
    /// [bots] Mac bot page: request ids of the open cards its bottom panel shows in place of the
    /// composer. The thread leaves those cards out; once answered, each reads as one gray line
    /// ("Approved · Open TextEdit"). Nil everywhere else.
    var timelineBotPanelRequestIds: Set<String>? {
        get { self[TimelineBotPanelRequestIdsKey.self] }
        set { self[TimelineBotPanelRequestIdsKey.self] = newValue }
    }
}

/// [bots] Design v4 on the Mac: draws each approval card of a bot's thread (open card or answered
/// trace), in the thread. Set by the Mac bot page; nil everywhere else.
public struct TimelineBotApprovalItem: Sendable {
    public let make: @MainActor @Sendable (_ item: TurnItem, _ callbacks: TurnItemCallbacks) -> AnyView
    public init(_ make: @escaping @MainActor @Sendable (_ item: TurnItem, _ callbacks: TurnItemCallbacks) -> AnyView) {
        self.make = make
    }
}

public extension EnvironmentValues {
    @Entry var timelineBotApprovalItem: TimelineBotApprovalItem? = nil
}

/// [CORE-1] An approval request in the thread: ApprovalCard while it waits, then one gray line
/// ("Allowed · git push") with the full request a click away.
public struct TimelineApprovalRow: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.timelineContext) private var context
    @Environment(\.timelineBotApprovalItem) private var botItem
    @Environment(\.requestCardFills) private var fills
    let item: TurnItem
    let callbacks: TurnItemCallbacks
    @State private var responding = false

    public init(item: TurnItem, callbacks: TurnItemCallbacks) {
        self.item = item
        self.callbacks = callbacks
    }

    /// Libellés (`Of`) selon le genre de demande.
    var kindLabel: (label: String, detailLabel: String, icon: String) {
        if SecretApprovalID.isUnlock(item.kind.requestId) { return ("Password manager locked", "Details", "lock") }
        if item.isSecretApproval { return ("Saved password approval", "Details", "key") }
        if item.kind.command != nil { return ("Command approval", "Command", "terminal") }
        let t = (item.kind.title ?? "").lowercased()
        if t.contains("read") || t.contains("lire") { return ("File read approval", "File to read", "eye") }
        if t.contains("file") || t.contains("fichier") || item.kind.path != nil { return ("File change approval", "File change", "square.and.pencil") }
        return ("App permission approval", "Permission request", "wrench")
    }

    var pending: Bool { item.kind.decision == nil && item.kind.requestId != nil }

    /// [bots] A bot's card reads as one plain sentence ("Ops wants to · Open TextEdit"), no tool jargon.
    private var isBot: Bool { context.isBotThread || BotApprovalText.isBotCard(previewPath: item.kind.previewPath) }

    @Environment(\.timelineBotPanelRequestIds) private var panelIds

    public var body: some View {
        if isBot, let botItem {
            botItem.make(item, callbacks)
        } else if isBot {
            if pending, let reqId = item.kind.requestId, panelIds?.contains(reqId) == true {
                // [bots] The Mac bot page's bottom panel asks for it: nothing here until it is answered.
                Color.clear.frame(height: 0).accessibilityHidden(true)
            } else if pending { botPendingRow } else { botResolvedRow }
        } else if pending { pendingRow } else { resolvedRow }
    }

    private var botAction: String { item.secretApprovalTitle ?? BotApprovalText.humanize(detail) }

    /// [CORE-1] The shared card, at most 480 pt wide in the thread.
    private func openCard(bot: Bool) -> some View {
        let k = kindLabel
        let command = item.kind.command ?? item.kind.path
        let message = bot ? botAction : (item.kind.title.flatMap { $0.isEmpty ? nil : $0 } ?? k.label)
        return ApprovalCard(
            subject: bot ? .bot : .command,
            source: item.kind.subagentName,
            requestId: item.kind.requestId,
            message: message,
            command: item.isSecretApproval ? command : bot || command == message ? nil : command,
            details: [item.kind.reason, item.kind.hookDigest.map { "hook \($0.prefix(8))" }].compactMap { $0 },
            previewPath: item.kind.previewPath,
            previewTarget: item.kind.previewTarget,
            disabled: responding || item.kind.requestId == nil
        ) { answer in
            guard let reqId = item.kind.requestId, !responding else { return }
            responding = true
            callbacks.onApprove(reqId, answer.scope.mode, answer.feedback)
        }
        .frame(maxWidth: fills ? .infinity : 480, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, fills ? 0 : 26)
        .padding(.vertical, fills ? 0 : 4)
        .accessibilityLabel(bot ? ApprovalWords.header : k.label)
        .e2eMarker("fd.approval.card", value: item.kind.requestId ?? "")
        // An answer that did not land gives the buttons back after a while.
        .task(id: responding) {
            guard responding else { return }
            try? await Task.sleep(for: .seconds(15))
            if !Task.isCancelled { responding = false }
        }
    }

    private var botPendingRow: some View { openCard(bot: true) }

    private var botResolvedRow: some View {
        ApprovalTraceLine(decision: item.kind.decision, action: item.secretApprovalShortTitle ?? botAction, requestId: item.kind.requestId)
            .padding(.leading, 26)
    }

    private var detail: String { item.kind.command ?? item.kind.title ?? kindLabel.label }

    private var pendingRow: some View { openCard(bot: false) }

    private var resolvedRow: some View {
        let full = [item.kind.title, item.kind.command].compactMap { $0 }.filter { !$0.isEmpty }
        return ApprovalTraceWithRetry(item: item,
                                      action: item.secretApprovalShortTitle ?? detail.split(whereSeparator: \.isNewline).first.map(String.init) ?? detail,
                                      detail: full.joined(separator: "\n"))
            .padding(.leading, 26)
    }
}

/// Trace d'une question (`user_input_request`) dans la timeline : "Input requested · <question>"
/// tant qu'elle est ouverte (on y répond dans le tiroir du composer), "Answered questions · <réponse>" ensuite.
public struct TimelineQuestionRecordRow: View {
    @Environment(\.colorScheme) private var scheme
    let item: TurnItem

    public init(item: TurnItem) { self.item = item }

    public var body: some View {
        let answered = item.kind.answer != nil
        HStack(spacing: 8) {
            Image(systemName: "message")
                .glyphFont(11)
                .foregroundStyle(FStyle.fgMuted(scheme))
                .frame(width: 16)
            Text(answered ? "Answered questions" : "Input requested")
                .textFont(12)
                .foregroundStyle(FStyle.fgMuted(scheme))
            Text("· \(item.kind.prompt ?? "")")
                .textFont(12)
                .foregroundStyle(FStyle.fgMuted(scheme).opacity(0.7))
                .lineLimit(1)
                .truncationMode(.tail)
            if let a = item.kind.answer, !a.isEmpty {
                Text(a)
                    .textFont(12, weight: .medium)
                    .foregroundStyle(FStyle.fg(scheme))
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}
