import SwiftUI
import FondationWidgetCore

// [CORE-1] The one approval card, Mac and iOS, thread and bot (grown from the design v4 bot card).
// Header: amber dot, "Needs your OK", the source on the right. Body: one human sentence, then the
// target (the command in monospace, or the screen with the target ringed). Actions: "Not now",
// "Allow" and a "More options" menu (ApprovalVerb.more). Once answered, surfaces draw
// ApprovalTraceLine instead. Today rows use ApprovalActions in their compact size.
// E2E contract: "Allow" is fd.approval.approve, "Not now" is fd.approval.decline.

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
        case .deny: .decline
        }
    }
}

public struct ApprovalCard: View {
    @Environment(\.colorScheme) private var scheme
    let subject: ApprovalSubject
    let source: String?
    let bot: Bot?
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

    /// - subject: `.command` (Allow answers once) or `.bot` (Allow answers for the session).
    /// - source: right of the header ("Ops", "notes-app", a subagent), or nil.
    /// - bot: the bot asking, drawn as its face before the header.
    /// - message: one human sentence (the bot's words, the request title).
    /// - command: the target in monospace (a command, a path), or nil.
    /// - details: small gray lines under it (reason, hook).
    /// - newAppLine: "TextEdit is new for Ops", or nil.
    /// - appName: the app of "Always allow <App>" (bots), nil to leave that choice out.
    /// - notice: a gray sentence above the buttons ("no longer available").
    /// - footnote: a gray line under the buttons ("This connection cannot respond to approvals.").
    /// - allowsNote: false where the endpoint takes no note.
    public init(subject: ApprovalSubject, source: String? = nil, bot: Bot? = nil, message: String,
                command: String? = nil, details: [String] = [], newAppLine: String? = nil, appName: String? = nil,
                previewPath: String? = nil, previewTarget: [Double]? = nil, notice: String? = nil,
                disabled: Bool, footnote: String? = nil, allowsNote: Bool = true,
                onAnswer: @escaping (ApprovalAnswer) -> Void) {
        self.subject = subject
        self.source = source.flatMap { $0.isEmpty ? nil : $0 }
        self.bot = bot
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

    private var dark: Bool { scheme == .dark }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Text(message)
                .font(.system(size: 15, weight: .medium))
                .lineSpacing(2)
                .foregroundStyle(Color.primary)
                .lineLimit(8)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 6)
            if let command {
                ApprovalCommandBox(text: command).padding(.top, 8)
            }
            ForEach(Array(details.enumerated()), id: \.offset) { _, line in
                Text(line).font(.system(size: 12)).foregroundStyle(Color.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 4)
            }
            if let newAppLine {
                Text(newAppLine).font(.system(size: 12)).foregroundStyle(Color.secondary).padding(.top, 4)
            }
            if let previewPath {
                BotApprovalPreview(path: previewPath, target: previewTarget, maxHeight: 200)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .padding(.top, 10)
            }
            if let notice {
                Text(notice).font(.system(size: 13)).lineSpacing(2).foregroundStyle(Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 8)
            }
            ApprovalActions(subject: subject, appName: appName, allowsNote: allowsNote, disabled: disabled, onAnswer: onAnswer)
                .padding(.top, 12)
            if let footnote {
                Text(footnote).font(.system(size: 12)).foregroundStyle(Color.secondary).padding(.top, 8)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(dark ? Color(white: 0.067) : Color.primary.opacity(0.035),
                    in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous)
            .stroke(Color.primary.opacity(dark ? 0.2 : 0.12), lineWidth: 0.5))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(ApprovalWords.header)
    }

    private var header: some View {
        HStack(spacing: 6) {
            if let bot { BotAvatar(bot: bot, size: 22).padding(.trailing, 2) }
            Circle().fill(FTone.needsYou.color).frame(width: 6, height: 6)
            Text(ApprovalWords.header)
                .font(.system(size: 11, weight: .semibold)).tracking(0.2)
                .foregroundStyle(FTone.needsYou.color)
            Spacer(minLength: 8)
            if let source {
                Text(source).font(.system(size: 11)).foregroundStyle(Color.secondary).lineLimit(1).truncationMode(.tail)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// The command or path of a card: monospace on a quiet fill, capped and scrolling. A text past
/// `ApprovalTextCut.length` shows its start, the notice, then its end.
struct ApprovalCommandBox: View {
    let text: String

    var body: some View {
        let cut = ApprovalTextCut.cut(text)
        VStack(alignment: .leading, spacing: 6) {
            box(cut.head, fromEnd: false)
            if cut.hidden > 0 {
                Text(ApprovalTextCut.notice(hidden: cut.hidden)).font(.system(size: 12)).foregroundStyle(FTone.warning.color)
                box(cut.tail, fromEnd: true)
            }
        }
    }

    private func box(_ s: String, fromEnd: Bool) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                Text(s)
                    .font(.system(size: 13, design: .monospaced))
                    .lineSpacing(2)
                    .foregroundStyle(Color.primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Color.clear.frame(height: 1).id("end")
            }
            .frame(maxHeight: 160)
            .fixedSize(horizontal: false, vertical: true)
            .onAppear { if fromEnd { proxy.scrollTo("end", anchor: .bottom) } }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

/// "Not now", "Allow" and the "More options" menu. `.regular` in a card, `.compact` in a Today row.
/// On the Mac, a click posted by Fondation Computer Helper never answers: a bot cannot approve its
/// own action.
public struct ApprovalActions: View {
    public enum Size: Sendable { case regular, compact }
    @Environment(\.colorScheme) private var scheme
    let subject: ApprovalSubject
    let appName: String?
    let allowsNote: Bool
    let disabled: Bool
    let size: Size
    let onAnswer: (ApprovalAnswer) -> Void
    @State private var noting = false
    @State private var note = ""

    public init(subject: ApprovalSubject, appName: String? = nil, allowsNote: Bool = true, disabled: Bool,
                size: Size = .regular, onAnswer: @escaping (ApprovalAnswer) -> Void) {
        self.subject = subject
        self.appName = appName
        self.allowsNote = allowsNote
        self.disabled = disabled
        self.size = size
        self.onAnswer = onAnswer
    }

    private var dark: Bool { scheme == .dark }
    private var height: CGFloat { size == .regular ? 40 : 26 }

    public var body: some View {
        HStack(spacing: size == .regular ? 8 : 6) {
            capsule(.notNow, primary: false)
                .accessibilityIdentifier("fd.approval.decline") // E2E contract
            capsule(.allow, primary: true)
                .accessibilityIdentifier("fd.approval.approve") // E2E contract
            moreMenu
        }
        .disabled(disabled)
        .opacity(disabled ? 0.5 : 1)
        .alert(ApprovalWords.noteTitle, isPresented: $noting) {
            TextField(ApprovalWords.notePlaceholder, text: $note)
            Button(ApprovalWords.cancel, role: .cancel) { note = "" }
            Button(ApprovalWords.noteSend) {
                answer(.declineWithNote, feedback: note)
                note = ""
            }
        } message: {
            Text(ApprovalWords.notePrompt)
        }
        #if os(macOS)
        .onAppear { HelperEventGuard.install() }
        #endif
    }

    private func capsule(_ verb: ApprovalVerb, primary: Bool) -> some View {
        let fill: Color = primary ? (dark ? .white : .black) : Color.primary.opacity(dark ? 0.09 : 0.06)
        let label: Color = primary ? (dark ? .black : .white) : Color.primary
        return Button { answer(verb) } label: {
            Text(verb.title())
                .font(.system(size: size == .regular ? 14 : 12, weight: size == .regular ? .semibold : .medium))
                .foregroundStyle(label)
                .padding(.horizontal, size == .regular ? 12 : 10)
                .frame(maxWidth: size == .regular ? .infinity : nil, minHeight: height)
                .background(fill, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(BotCapsulePressStyle())
        .accessibilityLabel(verb.title())
        .accessibilityHint(verb.hint(for: subject))
    }

    private var moreMenu: some View {
        Menu {
            ForEach(ApprovalVerb.more(for: subject, appName: appName, allowsNote: allowsNote), id: \.self) { verb in
                Button(role: verb.declines ? .destructive : nil) {
                    if verb == .declineWithNote { noting = true } else { answer(verb) }
                } label: {
                    Label(verb.title(app: appName), systemImage: verb.systemImage)
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: size == .regular ? 14 : 12, weight: .semibold))
                .foregroundStyle(Color.primary)
                .frame(width: height, height: height)
                .background(Color.primary.opacity(dark ? 0.09 : 0.06), in: Circle())
                .contentShape(Circle())
        }
        #if os(macOS)
        .menuStyle(.button)
        .buttonStyle(.plain)
        #endif
        .menuIndicator(.hidden)
        .fixedSize()
        .help(ApprovalWords.moreOptions)
        .accessibilityLabel(ApprovalWords.moreOptions)
    }

    private func answer(_ verb: ApprovalVerb, feedback: String? = nil) {
        #if os(macOS)
        guard !HelperEventGuard.ignoresCurrentEvent() else { return }
        #endif
        onAnswer(ApprovalAnswer(verb: verb, subject: subject, feedback: feedback))
    }
}

/// An answered (or expired) approval: one gray line, "Allowed for this session · git push".
/// With `detail`, a tap opens the full text under it. E2E: fd.approval.decision, value the daemon
/// decision string.
public struct ApprovalTraceLine: View {
    let decision: ApprovalDecisionValue?
    let action: String
    let detail: String?
    let fontSize: CGFloat
    @State private var expanded = false
    @Environment(\.colorScheme) private var scheme

    public init(decision: ApprovalDecisionValue?, action: String, detail: String? = nil, fontSize: CGFloat = 12) {
        self.decision = decision
        self.action = action
        let d = detail?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.detail = d?.isEmpty == false ? d : nil
        self.fontSize = fontSize
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                // Theme muted grey, not .secondary: in light mode .secondary is 3.4:1 on white and
                // .secondary at 75 % is under 3:1 (E2E G2 light audit, 12 pt text). fgMuted is
                // 4.5:1 or more on every theme background.
                Text(ApprovalWords.outcome(decision?.scope)).foregroundStyle(T3.fgMuted(scheme))
                if !action.isEmpty {
                    Text("· \(action)")
                        .foregroundStyle(T3.fgMuted(scheme))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                if detail != nil {
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: fontSize - 3, weight: .semibold))
                        .foregroundStyle(T3.fgMuted(scheme))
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
            if expanded, let detail {
                ApprovalCommandBox(text: detail).transition(.opacity)
            }
        }
    }
}
