import SwiftUI

/// Décision d'une `approval_request` (serde : "approve_once", "approve_session", {"deny":{"feedback":…}}).
public enum ApprovalDecisionValue: Codable, Sendable, Equatable {
    case approveOnce
    case approveSession
    case deny(feedback: String?)

    private struct DenyBody: Codable { let feedback: String? }
    private enum Keys: String, CodingKey { case deny }

    public init(from decoder: Decoder) throws {
        if let s = try? decoder.singleValueContainer().decode(String.self) {
            switch s {
            case "approve_session": self = .approveSession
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
        case .deny(let fb):
            var c = encoder.container(keyedBy: Keys.self)
            try c.encode(DenyBody(feedback: fb), forKey: .deny)
        }
    }
}

/// Rangée T3 `TimelinePendingApprovalRow` (ReadOnlyThreadTimeline `kf`) : icône + "Command" et la
/// commande en monospace, puis, retrait 30 px, "Waiting for approval" et les actions
/// Decline / Approve + "More approval options" (Cancel, Always allow this session).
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

/// Une fois tranchée, la demande reste dans la timeline comme trace T3 "Approval requested · <commande>".
public struct TimelineApprovalRow: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.timelineContext) private var context
    @Environment(\.timelineBotApprovalItem) private var botItem
    let item: TurnItem
    let callbacks: TurnItemCallbacks
    @State private var responding = false

    public init(item: TurnItem, callbacks: TurnItemCallbacks) {
        self.item = item
        self.callbacks = callbacks
    }

    /// Libellés T3 (`Of`) selon le genre de demande.
    var kindLabel: (label: String, detailLabel: String, icon: String) {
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

    private var botAction: String { BotApprovalText.humanize(detail) }

    private var botPendingRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Circle().fill(FondationPalette.amber).frame(width: 6, height: 6)
                Text("\(item.kind.subagentName.flatMap { $0.isEmpty ? nil : $0 } ?? "Bot") wants to")
                    .font(.system(size: 12))
                    .foregroundStyle(T3.fgMuted(scheme))
            }
            Text(botAction)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(T3.fg(scheme))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if let path = item.kind.previewPath {
                BotApprovalPreview(path: path, target: item.kind.previewTarget, maxHeight: 200)
                    .frame(maxWidth: 380, alignment: .leading)
            }
            if let reqId = item.kind.requestId {
                TimelineApprovalActions(disabled: responding) { mode, fb in
                    responding = true
                    callbacks.onApprove(reqId, mode, fb)
                }
            }
        }
        .padding(.leading, 26)
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Approval needed")
        .e2eMarker("fd.approval.card", value: item.kind.requestId ?? "")
    }

    private var botResolvedRow: some View {
        HStack(spacing: 6) {
            Text(BotApprovalText.decisionLabel(item.kind.decision))
                .foregroundStyle(T3.fgMuted(scheme))
            Text("· \(botAction)")
                .foregroundStyle(T3.fgMuted(scheme).opacity(0.7))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .font(.system(size: 12))
        .padding(.leading, 26)
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .e2eMarker("fd.approval.decision", value: decisionValue)
    }

    /// E2E bench (scripts/e2e-user/CONTRACT.md): the daemon's decision string.
    private var decisionValue: String {
        switch item.kind.decision {
        case .approveOnce: "approve_once"
        case .approveSession: "approve_session"
        case .deny: "decline"
        case nil: ""
        }
    }

    private var detail: String { item.kind.command ?? item.kind.title ?? kindLabel.label }

    private var pendingRow: some View {
        let k = kindLabel
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: k.icon)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(T3.fgMuted(scheme))
                    .frame(width: 16)
                VStack(alignment: .leading, spacing: 2) {
                    Text(k.detailLabel)
                        .font(.system(size: 12))
                        .foregroundStyle(T3.fgMuted(scheme))
                    ScrollView {
                        Text(detail)
                            .font(.system(size: 12, design: .monospaced))
                            .lineSpacing(3)
                            .foregroundStyle(T3.fg(scheme))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 160)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                if let sub = item.kind.subagentName, !sub.isEmpty {
                    Text(sub).font(.system(size: 12)).foregroundStyle(T3.fgMuted(scheme))
                }
                if item.kind.command != nil, let t = item.kind.title, !t.isEmpty {
                    Text(t).font(.system(size: 12)).foregroundStyle(T3.fgMuted(scheme)).textSelection(.enabled)
                }
                if let d = item.kind.hookDigest {
                    Text("hook \(d.prefix(8))").font(.system(size: 11, design: .monospaced)).foregroundStyle(T3.fgMuted(scheme))
                }
                // Bot card: the screen with the target of the action ringed.
                if let path = item.kind.previewPath {
                    BotApprovalPreview(path: path, target: item.kind.previewTarget, maxHeight: 220)
                        .frame(maxWidth: 420, alignment: .leading)
                        .padding(.vertical, 4)
                }
                HStack(spacing: 8) {
                    HStack(spacing: 4) {
                        Image(systemName: "clock").font(.system(size: 10))
                        Text("Waiting for approval").font(.system(size: 12))
                    }
                    .foregroundStyle(FondationPalette.amber)
                    if let reqId = item.kind.requestId {
                        TimelineApprovalActions(disabled: responding) { mode, fb in
                            responding = true
                            callbacks.onApprove(reqId, mode, fb)
                        }
                    }
                }
            }
            .padding(.leading, 26)
            .padding(.bottom, 4)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(k.label)
        .e2eMarker("fd.approval.card", value: item.kind.requestId ?? "")
    }

    private var resolvedRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "message")
                .font(.system(size: 11))
                .foregroundStyle(T3.fgMuted(scheme))
                .frame(width: 16)
            Text("Approval requested")
                .font(.system(size: 12))
                .foregroundStyle(T3.fgMuted(scheme))
            Text("· \(detail)")
                .font(.system(size: 12))
                .foregroundStyle(T3.fgMuted(scheme).opacity(0.7))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .e2eMarker("fd.approval.decision", value: decisionValue)
    }
}

/// Actions T3 (`hf`) : Decline (contour), Approve (plein) ; Cancel et "Always allow this session"
/// dans le menu "More approval options".
public struct TimelineApprovalActions: View {
    @Environment(\.colorScheme) private var scheme
    let disabled: Bool
    let respond: (String, String?) -> Void

    public init(disabled: Bool, respond: @escaping (String, String?) -> Void) {
        self.disabled = disabled
        #if os(macOS)
        // A click or key posted by Fondation Computer Helper never answers a card: a bot cannot
        // approve its own action (final review C2).
        self.respond = { mode, feedback in
            guard !HelperEventGuard.ignoresCurrentEvent() else { return }
            respond(mode, feedback)
        }
        #else
        self.respond = respond
        #endif
    }

    public var body: some View {
        HStack(spacing: 8) {
            Button { respond("deny", nil) } label: {
                Text("Decline").font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 10).frame(height: 26)
                    .foregroundStyle(T3.fg(scheme))
                    .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(T3.border(scheme)))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("fd.approval.decline")
            Button { respond("once", nil) } label: {
                Text("Approve").font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 10).frame(height: 26)
                    .foregroundStyle(T3.canvas(scheme))
                    .background(T3.fg(scheme))
                    .clipShape(RoundedRectangle(cornerRadius: 7))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("fd.approval.approve")
            Menu {
                Button("Cancel") { respond("deny", "Cancelled by the user") }
                Button("Always allow this session") { respond("session", nil) }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(T3.fg(scheme))
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            #if os(macOS)
            // `.borderlessButton` ignorait le cadre du libellé : le bouton tombait à ~18 × 14 pt,
            // plus petit que Decline / Approve. Bouton simple : 26 × 26, aligné sur ses voisins.
            .menuStyle(.button)
            .buttonStyle(.plain)
            #endif
            .menuIndicator(.hidden)
            .fixedSize()
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(T3.border(scheme)))
            .help("More approval options")
            .accessibilityLabel("More approval options")
        }
        .disabled(disabled)
        #if os(macOS)
        .onAppear { HelperEventGuard.install() }
        #endif
    }
}

/// Trace T3 d'une question (`user_input_request`) dans la timeline : "Input requested · <question>"
/// tant qu'elle est ouverte (on y répond dans le tiroir du composer), "Answered questions · <réponse>" ensuite.
public struct TimelineQuestionRecordRow: View {
    @Environment(\.colorScheme) private var scheme
    let item: TurnItem

    public init(item: TurnItem) { self.item = item }

    public var body: some View {
        let answered = item.kind.answer != nil
        HStack(spacing: 8) {
            Image(systemName: "message")
                .font(.system(size: 11))
                .foregroundStyle(T3.fgMuted(scheme))
                .frame(width: 16)
            Text(answered ? "Answered questions" : "Input requested")
                .font(.system(size: 12))
                .foregroundStyle(T3.fgMuted(scheme))
            Text("· \(item.kind.prompt ?? "")")
                .font(.system(size: 12))
                .foregroundStyle(T3.fgMuted(scheme).opacity(0.7))
                .lineLimit(1)
                .truncationMode(.tail)
            if let a = item.kind.answer, !a.isEmpty {
                Text(a)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(T3.fg(scheme))
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}
