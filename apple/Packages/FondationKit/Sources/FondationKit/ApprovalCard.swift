import SwiftUI
import FondationWidgetCore

// [CORE-1] The one approval card, Mac and iOS, thread and bot.
// Header: a quiet symbol tile (or the bot's face) and what is asked, in the words of the request
// (ApprovalSummary), the source on the right. Body: the target in a monospace inset that expands, a
// long title in another one, and an amber risk line only when the request is destructive or reaches
// outside the project. Actions (ApprovalActions.swift): one primary "Allow", "Not now", and the
// rarer verbs in the "..." menu. The surface is solid with one hairline (ApprovalCardParts.swift).
// Once answered, surfaces draw ApprovalTraceLine instead. Today rows use ApprovalActions compact.
// E2E contract: the card's surfaces mark fd.approval.card; "Allow" is fd.approval.approve,
// "Not now" is fd.approval.decline, the answered line fd.approval.decision.


/// One answer to an approval: the verb chosen, what it sends, and the note of "Decline with a note".
public struct ApprovalAnswer: Sendable, Equatable {
    public let verb: ApprovalVerb
    public let scope: ApprovalScope
    public let feedback: String?

    public init(verb: ApprovalVerb, subject: ApprovalSubject, feedback: String? = nil) {
        self.verb = verb
        self.scope = verb.scope(for: subject)
        let note = feedback?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.feedback = verb.declines ? (note?.isEmpty == false ? note : nil) : nil
    }
}

public extension ApprovalDecisionValue {
    /// The scope this decision sent.
    var scope: ApprovalScope {
        switch self {
        case .approveOnce: .once
        case .approveSession: .session
        case .approveAlways: .always
        case .deny: .decline
        }
    }

    /// Notes the daemon writes when it closes a request nobody answered in time: the provider
    /// stopped waiting (`CARD_EXPIRED_NOTE`, "Expired: ...") or a bot card timed out (`timeout`).
    /// On the wire these are declines.
    static let expiredNotes: Set<String> = ["timeout"]
    /// Note of a request closed because the run stopped first (a Stop, a crash, a restart).
    static let stoppedNote = "stopped"

    private var note: String? {
        guard case .deny(let feedback) = self else { return nil }
        return feedback?.trimmingCharacters(in: .whitespaces)
    }

    /// True when the request timed out: the line says "Expired", not "Declined".
    var expired: Bool {
        guard let note else { return false }
        return Self.expiredNotes.contains(note) || note.hasPrefix("Expired")
    }

    /// True when the run stopped before an answer: the line says "Stopped".
    var stopped: Bool { note == Self.stoppedNote }

    /// The scope the answered line shows: nil when nobody answered (expired or stopped).
    var shownScope: ApprovalScope? { expired || stopped ? nil : scope }

    /// The word of the answered line: "Allowed", "Declined", "Expired" or "Stopped".
    var outcomeWord: String { stopped ? ApprovalWords.stopped : ApprovalWords.outcome(shownScope) }
}


public struct ApprovalCard: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.requestCardPlace) private var place
    let subject: ApprovalSubject
    let source: String?
    let bot: Bot?
    let requestId: String?
    let message: String
    let command: String?
    let details: [String]
    let newAppLine: String?
    let appName: String?
    let previewPath: String?
    let previewTarget: [Double]?
    let notice: String?
    let disabled: Bool
    let footnote: String?
    let allowsNote: Bool
    let onAnswer: (ApprovalAnswer) -> Void

    /// - subject: `.command` (a thread request) or `.bot` (a bot acting on the Mac).
    /// - source: right of the header ("Ops", "notes-app", a subagent), or nil.
    /// - bot: the bot asking, drawn as its face in place of the symbol tile.
    /// - requestId: the request answered. One of a saved password (`secapr_`, #2) draws `command` as
    ///   plain lines and offers the answers of that request (SecretApprovalCard.swift).
    /// - message: the request title (thread) or the bot's sentence. ApprovalSummary says where a
    ///   thread card shows it: the headline, or a box when it is long.
    /// - command: the target in monospace (a command, a path), or nil.
    /// - details: small gray lines under it (reason, hook).
    /// - newAppLine: "TextEdit is new for Ops", or nil.
    /// - appName: the app of "Always allow <App>" (bots), nil to leave that choice out.
    /// - notice: a gray sentence above the buttons ("no longer available").
    /// - footnote: a gray line under the buttons ("This connection cannot respond to approvals.").
    /// - allowsNote: false where the endpoint takes no note.
    public init(subject: ApprovalSubject, source: String? = nil, bot: Bot? = nil, requestId: String? = nil, message: String,
                command: String? = nil, details: [String] = [], newAppLine: String? = nil, appName: String? = nil,
                previewPath: String? = nil, previewTarget: [Double]? = nil, notice: String? = nil,
                disabled: Bool, footnote: String? = nil, allowsNote: Bool = true,
                onAnswer: @escaping (ApprovalAnswer) -> Void) {
        self.subject = subject
        self.source = source.flatMap { $0.isEmpty ? nil : $0 }
        self.bot = bot
        self.requestId = requestId
        self.message = message
        self.command = command.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        self.details = details.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        self.newAppLine = newAppLine
        self.appName = appName
        self.previewPath = previewPath
        self.previewTarget = previewTarget
        self.notice = notice
        self.disabled = disabled
        self.footnote = footnote
        self.allowsNote = allowsNote
        self.onAnswer = onAnswer
    }

    /// What the header says. A bot speaks its own sentence; a thread request reads in plain words.
    var summary: ApprovalSummary {
        let s = ApprovalSummary.of(title: message, command: command)
        guard subject == .bot else { return s }
        return ApprovalSummary(kind: s.kind, headline: message, systemImage: s.systemImage, risk: s.risk)
    }

    @ViewBuilder public var body: some View {
        if let requestId, SecretApprovalID.matches(requestId) {
            SecretApprovalContent(requestId: requestId, subject: subject, bot: bot, title: message, detail: command,
                                  notice: notice, footnote: footnote, disabled: disabled, onAnswer: onAnswer)
        } else {
            standard
        }
    }

    private var standard: some View {
        let s = summary
        // On a panel at the largest text sizes the command comes first: there may be room for one line.
        let commandLeads = place != nil && typeSize.isAccessibilitySize
        return RequestCardStack {
            if commandLeads { boxes(s) }
            ApprovalCardHeader(bot: bot, systemImage: s.systemImage, headline: s.headline, source: source)
            if !commandLeads { boxes(s) }
            if s.givesNoDetail {
                Text(ApprovalSummary.noDetail).textFont(ApprovalMetrics.subtitle).foregroundStyle(FStyle.fgMuted(scheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let risk = s.risk {
                ApprovalRiskLine(risk: risk)
            }
            if !details.isEmpty || newAppLine != nil {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(details.enumerated()), id: \.offset) { _, line in
                        Text(line).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                    if let newAppLine { Text(newAppLine).fixedSize(horizontal: false, vertical: true) }
                }
                .textFont(ApprovalMetrics.small)
                .foregroundStyle(FStyle.fgMuted(scheme))
            }
            if let previewPath {
                BotApprovalPreview(path: previewPath, target: previewTarget, maxHeight: 200)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            if let notice {
                Text(notice).textFont(ApprovalMetrics.subtitle).lineSpacing(2).foregroundStyle(FStyle.fgMuted(scheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if place != nil { footnoteLine }
        } actions: {
            ApprovalActions(subject: subject, appName: appName, allowsNote: allowsNote, disabled: disabled, onAnswer: onAnswer)
                .id(requestId) // a note belongs to its request
                .padding(.top, 2)
            if place == nil { footnoteLine }
        }
        .modifier(ApprovalCardSurface())
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(ApprovalWords.header): \(s.headline)")
    }

    /// What runs or changes, then a title too long for the header.
    @ViewBuilder private func boxes(_ s: ApprovalSummary) -> some View {
        if let command { ApprovalCommandBox(text: command) }
        if let request = s.request { ApprovalCommandBox(text: request) }
    }

    /// Under the buttons, or with what scrolls on a panel.
    @ViewBuilder private var footnoteLine: some View {
        if let footnote {
            Text(footnote).textFont(ApprovalMetrics.small).foregroundStyle(FStyle.fgMuted(scheme))
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// An answered (or expired) approval: one gray line with one glyph, "Allowed for this session · git push".
/// With `detail`, a tap opens the full text under it. E2E: fd.approval.decision, value the daemon
/// decision string.
public struct ApprovalTraceLine: View {
    let decision: ApprovalDecisionValue?
    let action: String
    let detail: String?
    /// The detail of a saved password card: plain lines, never a command.
    let secret: SecretApprovalDetail?
    let requestId: String?
    @TextSize private var fontSize: CGFloat
    @State private var expanded = false
    @Environment(\.colorScheme) private var scheme

    public init(decision: ApprovalDecisionValue?, action: String, detail: String? = nil, secret: SecretApprovalDetail? = nil,
                requestId: String? = nil, fontSize: CGFloat = 12) {
        self.secret = secret
        self.requestId = requestId
        self.decision = decision
        self.action = action
        let d = detail?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.detail = d?.isEmpty == false ? d : nil
        _fontSize = TextSize(wrappedValue: fontSize)
    }

    /// The word of the line. "Allowed" would be wrong on an unlock card: it allows nothing.
    var word: String {
        guard let decision else { return ApprovalWords.expired }
        return decision.scope.approves && SecretApprovalID.isUnlock(requestId) ? ApprovalWords.unlockRequested : decision.outcomeWord
    }

    /// One quiet glyph per outcome, same grey for all: allowed, declined, expired, stopped.
    static func symbol(for decision: ApprovalDecisionValue?) -> String {
        decision?.stopped == true ? "stop" : symbol(decision?.shownScope)
    }

    static func symbol(_ scope: ApprovalScope?) -> String {
        switch scope {
        case .once, .session, .always: "checkmark"
        case .decline: "xmark"
        case nil: "clock"
        }
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Image(systemName: ApprovalTraceLine.symbol(for: decision))
                    .font(.system(size: fontSize - 2, weight: .semibold))
                    .foregroundStyle(FStyle.fgMuted(scheme))
                    .frame(width: fontSize + 2)
                    .accessibilityHidden(true)
                // Theme muted grey, not .secondary: in light mode .secondary is 3.4:1 on white and
                // .secondary at 75 % is under 3:1 (E2E G2 light audit, 12 pt text). fgMuted is
                // 4.5:1 or more on every theme background.
                Text(word).foregroundStyle(FStyle.fgMuted(scheme))
                if !action.isEmpty {
                    Text("· \(action)")
                        .foregroundStyle(FStyle.fgMuted(scheme))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                if detail != nil {
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: fontSize - 3, weight: .semibold))
                        .foregroundStyle(FStyle.fgMuted(scheme))
                }
                Spacer(minLength: 0)
            }
            .font(.system(size: fontSize))
            .padding(.vertical, 4)
            .contentShape(Rectangle())
            .onTapGesture { if detail != nil { withAnimation(.easeOut(duration: 0.18)) { expanded.toggle() } } }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(detail != nil ? .isButton : [])
            .e2eMarker("fd.approval.decision", value: decision?.scope.decision ?? "")
            if expanded, let secret {
                SecretApprovalLines(detail: secret).padding(.leading, fontSize + 6).transition(.opacity)
            } else if expanded, let detail {
                ApprovalCommandBox(text: detail).transition(.opacity)
            }
        }
    }
}
