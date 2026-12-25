import SwiftUI
import FondationWidgetCore

// [CORE-1] The buttons of an approval: one primary "Allow" (accent, Liquid Glass prominent on
// iOS 26), "Not now" secondary, and the rarer verbs (Allow once, Allow for this session, Always
// allow <App>, Decline with a note) in a menu on a round "..." button. Nothing is removed: the
// rarer verbs move to the menu. From the accessibility text sizes on, the buttons stack full
// width so they never leave the screen.
// E2E contract: "Allow" is fd.approval.approve, "Not now" is fd.approval.decline.

/// "Not now", "Allow" and the "More options" menu. `.regular` in a card, `.compact` in a Today row.
/// On the Mac, a click posted by Fondation Computer Helper never answers: a bot cannot approve its
/// own action.
public struct ApprovalActions: View {
    public enum Size: Sendable { case regular, compact }
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.requestCardPlace) private var place
    let subject: ApprovalSubject
    /// The answers a saved password card offers (#2), nil on every other card.
    let secretChoices: [ApprovalScope]?
    /// Who and what "Always allow" covers, said next to it in the menu.
    let alwaysScope: String?
    let primary: ApprovalVerb
    let appName: String?
    let allowsNote: Bool
    let disabled: Bool
    let size: Size
    let onAnswer: (ApprovalAnswer) -> Void
    @State private var confirming = false
    @State private var notConfirmed = false
    @State private var noting = false
    @State private var note = ""

    /// - requestId: a saved password request (`secapr_`) offers `choices` only: once and a refusal
    ///   where they are not known. "Always allow" is offered only with `alwaysScope`.
    public init(subject: ApprovalSubject, requestId: String? = nil, choices: [ApprovalScope]? = nil, alwaysScope: String? = nil, appName: String? = nil, allowsNote: Bool = true, disabled: Bool,
                size: Size = .regular, onAnswer: @escaping (ApprovalAnswer) -> Void) {
        self.subject = subject
        self.secretChoices = SecretApprovalID.matches(requestId) ? choices ?? [.once, .decline] : nil
        self.alwaysScope = alwaysScope
        self.primary = ApprovalVerb.primary(requestId: requestId)
        self.appName = appName
        self.allowsNote = allowsNote
        self.disabled = disabled
        self.size = size
        self.onAnswer = onAnswer
    }

    /// Stacked, full width buttons: a regular card at an accessibility text size.
    static func stacks(size: Size, typeSize: DynamicTypeSize) -> Bool {
        size == .regular && typeSize.isAccessibilitySize
    }

    /// Buttons keep their own width (Mac card) instead of sharing the row (iOS card).
    static func hugs(size: Size) -> Bool {
        #if os(macOS)
        size == .regular
        #else
        false
        #endif
    }

    var moreVerbs: [ApprovalVerb] {
        if let secretChoices { return ApprovalVerb.moreForSecret(choices: secretChoices).filter { $0 != .alwaysAllow || alwaysScope != nil } }
        return ApprovalVerb.more(for: subject, appName: appName, allowsNote: allowsNote)
    }

    public var body: some View {
        Group {
            if Self.stacks(size: size, typeSize: typeSize) {
                VStack(spacing: 8) {
                    allowButton
                    if place == nil {
                        declineButton
                        moreMenu(stacked: true)
                    } else { // two rows, not three: the request needs the height
                        HStack(spacing: 8) {
                            moreMenu(stacked: false)
                            declineButton
                        }
                    }
                }
            } else if Self.hugs(size: size) {
                // Mac card: native buttons at their own width, primary last on the right.
                HStack(spacing: 8) {
                    moreMenu(stacked: false)
                    Spacer(minLength: 0)
                    declineButton
                    allowButton
                }
            } else {
                // iOS card and Today row: same order as the Mac, the primary last where the thumb ends.
                HStack(spacing: size == .regular ? 8 : 6) {
                    moreMenu(stacked: false)
                    declineButton
                    allowButton
                }
            }
        }
        .disabled(disabled || confirming)
        .opacity(disabled ? 0.5 : 1)
        .alert(SecretApprovalWords.notConfirmed, isPresented: $notConfirmed) {}
        .alert(ApprovalWords.noteTitle, isPresented: $noting) {
            TextField(ApprovalWords.notePlaceholder, text: $note)
            Button(ApprovalWords.cancel, role: .cancel) { note = "" }
            Button(ApprovalWords.noteSend) {
                answer(.declineWithNote, feedback: note) // kept in the field: the card stays when it did not leave (#16)
            }
        } message: {
            Text(ApprovalWords.notePrompt)
        }
        #if os(macOS)
        .onAppear { HelperEventGuard.install() }
        #endif
    }

    private var allowButton: some View {
        verbButton(primary, primary: true)
            .accessibilityIdentifier("fd.approval.approve") // E2E contract
    }

    private var declineButton: some View {
        verbButton(.notNow, primary: false)
            .accessibilityIdentifier("fd.approval.decline") // E2E contract
    }

    private func verbButton(_ verb: ApprovalVerb, primary: Bool) -> some View {
        Button { answer(verb) } label: {
            Text(verb.title())
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(minWidth: Self.hugs(size: size) ? 64 : nil, maxWidth: size == .regular && !Self.hugs(size: size) ? .infinity : nil)
        }
        .buttonStyle(ApprovalButtonStyle(kind: primary ? .primary : .secondary, size: size))
        .accessibilityLabel(verb.title())
        .accessibilityHint(verb.hint(for: subject))
    }

    @ViewBuilder private func moreMenu(stacked: Bool) -> some View {
        if !moreVerbs.isEmpty { menu(stacked: stacked) }
    }

    private func menu(stacked: Bool) -> some View {
        Menu {
            ForEach(moreVerbs, id: \.self) { verb in
                if let scope = menuScope(verb) {
                    #if os(macOS)
                    Section(scope) { menuItem(verb) }
                    #else
                    menuItem(verb, scope: scope)
                    #endif
                } else {
                    menuItem(verb)
                }
            }
        } label: {
            if stacked {
                Text(ApprovalWords.moreOptions).frame(maxWidth: .infinity)
            } else {
                Image(systemName: "ellipsis")
            }
        }
        .modifier(ApprovalMenuLook(round: !stacked, size: size))
        .help(ApprovalWords.moreOptions)
        .accessibilityLabel(ApprovalWords.moreOptions)
        .accessibilityHint(secretChoices == nil ? "Allow for this session, allow once, or decline with a note"
            : moreVerbs.map { $0.title() }.joined(separator: ", "))
    }

    /// The line next to a verb whose reach its title does not say.
    func menuScope(_ verb: ApprovalVerb) -> String? { verb == .alwaysAllow ? alwaysScope : nil }

    private func menuItem(_ verb: ApprovalVerb, scope: String? = nil) -> some View {
        Button(role: verb.declines ? .destructive : nil) {
            if verb == .declineWithNote { noting = true } else { answer(verb) }
        } label: {
            if let scope { // the second text is the subtitle of the menu item
                Text(verb.title(app: appName))
                Text(scope)
                Image(systemName: verb.systemImage)
            } else {
                Label(verb.title(app: appName), systemImage: verb.systemImage)
            }
        }
    }

    private func answer(_ verb: ApprovalVerb, feedback: String? = nil) {
        #if os(macOS)
        guard !HelperEventGuard.ignoresCurrentEvent() else { return }
        #endif
        let answer = ApprovalAnswer(verb: verb, subject: subject, feedback: feedback)
        guard answer.scope == .always else { return onAnswer(answer) }
        // A lasting grant: the owner confirms first, as for "Always allow" of the remote desktop.
        confirming = true
        Task {
            let sent = await SecretApprovals.shared.sendConfirmed(answer, onAnswer)
            confirming = false
            notConfirmed = !sent
        }
    }
}

/// The three button looks of an approval. iOS 26: Liquid Glass (`.glassProminent` only for
/// Allow). Mac, older iOS and the compact Today row: solid capsules (accent for Allow, a quiet
/// fill for the rest), no glass.
struct ApprovalButtonStyle: PrimitiveButtonStyle {
    enum Kind { case primary, secondary, round }
    let kind: Kind
    let size: ApprovalActions.Size

    /// For a button that waits for an entry: the solid look does not fade by itself when it is off, the glass does.
    static var offOpacity: Double {
        #if os(iOS)
        if #available(iOS 26.0, *) { return 1 }
        #endif
        return 0.5
    }

    func makeBody(configuration: Configuration) -> some View {
        ApprovalStyledButton(configuration: configuration, kind: kind, size: size)
    }
}

private struct ApprovalStyledButton: View {
    let configuration: PrimitiveButtonStyleConfiguration
    let kind: ApprovalButtonStyle.Kind
    let size: ApprovalActions.Size
    @Environment(\.colorScheme) private var scheme

    #if os(macOS)
    private var height: CGFloat { size == .regular ? 28 : 24 }
    private var font: TextFont { .scaled(size == .regular ? 13 : 12, weight: kind == .primary ? .semibold : .medium) }
    #else
    private var height: CGFloat { size == .regular ? 44 : 32 }
    private var font: TextFont { .native(size == .regular ? .subheadline.weight(kind == .primary ? .semibold : .medium) : .footnote.weight(.medium)) }
    #endif

    var body: some View {
        #if os(iOS)
        if #available(iOS 26.0, *), size == .regular {
            glass
        } else {
            solid
        }
        #else
        solid
        #endif
    }

    #if os(iOS)
    @available(iOS 26.0, *)
    @ViewBuilder private var glass: some View {
        let button = Button(role: configuration.role) { configuration.trigger() } label: {
            configuration.label
                .textFont(font)
                .frame(minWidth: kind == .round ? 22 : nil, minHeight: 22)
        }
        .controlSize(.large)
        switch kind {
        case .primary:
            button.fAccentProminentButton().buttonBorderShape(.capsule)
        case .secondary:
            button.buttonStyle(.glass).buttonBorderShape(.capsule).foregroundStyle(FStyle.fg(scheme))
        case .round:
            button.buttonStyle(.glass).buttonBorderShape(.circle).foregroundStyle(FStyle.fg(scheme))
        }
    }
    #endif

    private var solid: some View {
        let fill: Color = kind == .primary ? FStyle.accent(scheme) : Color.primary.opacity(scheme == .dark ? 0.10 : 0.06)
        let label: Color = kind == .primary ? FStyle.onAccent(scheme) : FStyle.fg(scheme)
        return Button(role: configuration.role) { configuration.trigger() } label: {
            configuration.label
                .textFont(font)
                .foregroundStyle(label)
                .padding(.horizontal, kind == .round ? 0 : (size == .regular ? 14 : 10))
                .frame(minWidth: kind == .round ? height : nil, minHeight: height)
                .background(fill, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(BotCapsulePressStyle())
    }
}

/// The "More options" menu button: a round Liquid Glass button on iOS 26, a quiet solid circle
/// (or a full width capsule once stacked) elsewhere. Drawn on the menu's label, since a Menu
/// does not take a custom button style everywhere.
private struct ApprovalMenuLook: ViewModifier {
    let round: Bool
    let size: ApprovalActions.Size
    @Environment(\.colorScheme) private var scheme

    #if os(macOS)
    private var height: CGFloat { size == .regular ? 28 : 24 }
    private var font: TextFont { .scaled(size == .regular ? 13 : 12, weight: .semibold) }
    #else
    private var height: CGFloat { size == .regular ? 44 : 32 }
    private var font: TextFont { .native(size == .regular ? .subheadline.weight(.semibold) : .footnote.weight(.semibold)) }
    #endif

    func body(content: Content) -> some View {
        #if os(iOS)
        if #available(iOS 26.0, *), size == .regular {
            content
                .textFont(font)
                .foregroundStyle(FStyle.fg(scheme))
                .buttonStyle(.glass)
                .buttonBorderShape(round ? .circle : .capsule)
                .controlSize(.large)
                .menuIndicator(.hidden)
                .fixedSize(horizontal: round, vertical: false)
        } else {
            solid(content)
        }
        #else
        solid(content)
        #endif
    }

    private func solid(_ content: Content) -> some View {
        content
            .textFont(font)
            .foregroundStyle(FStyle.fg(scheme))
            .frame(minWidth: round ? height : nil, maxWidth: round ? height : .infinity, minHeight: height, maxHeight: height)
            .background(Color.primary.opacity(scheme == .dark ? 0.10 : 0.06), in: Capsule())
            .contentShape(Capsule())
            #if os(macOS)
            .menuStyle(.button)
            #endif
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize(horizontal: round, vertical: false)
    }
}
