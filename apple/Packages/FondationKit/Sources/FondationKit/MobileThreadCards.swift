// Cartes du fil propres à l'app iOS, copiées de l'app native (apps/mobile) :
// PendingApprovalCard, PendingUserInputCard, ProposedPlanCard, ligne de commande du journal
// (thread-work-log + thread-command-output). Le Mac garde ses cartes (SharedViews.swift).
#if os(iOS)
import SwiftUI
import FondationWidgetCore
import UIKit

// MARK: - Jetons de couleur (generated-uniwind-default-theme-variables.json)

enum MThread {
    static func cardAlt(_ s: ColorScheme) -> Color { s == .dark ? FStyle.hex(0x111111) : FStyle.hex(0xFCFCFC) }
    static func grouped(_ s: ColorScheme) -> Color { s == .dark ? FStyle.hex(0x1A1B1B) : FStyle.hex(0xF4F4F5) }
    static func border(_ s: ColorScheme) -> Color { s == .dark ? FStyle.hex(0x191919) : FStyle.hex(0xE4E4E7) }
    static func borderSubtle(_ s: ColorScheme) -> Color { s == .dark ? FStyle.hex(0x191919, 0.7) : FStyle.hex(0xE4E4E7, 0.7) }
    static func fg(_ s: ColorScheme) -> Color { s == .dark ? FStyle.hex(0xF5F5F5) : FStyle.hex(0x27272A) }
    static func secondaryFg(_ s: ColorScheme) -> Color { s == .dark ? FStyle.hex(0x838383) : FStyle.hex(0x6F6F79) }
    static func tertiaryFg(_ s: ColorScheme) -> Color { s == .dark ? FStyle.hex(0x818181) : FStyle.hex(0x6F6F79) }
    static func primary(_ s: ColorScheme) -> Color { s == .dark ? FStyle.hex(0x346BF1) : FStyle.hex(0x1B4ED8) }
    static func primaryText(_ s: ColorScheme) -> Color { s == .dark ? FStyle.hex(0x4B7CF3) : FStyle.hex(0x1B4ED8) }
    static func secondary(_ s: ColorScheme) -> Color { s == .dark ? FStyle.hex(0x111111) : FStyle.hex(0xFAFAFA) }
    static func secondaryLabel(_ s: ColorScheme) -> Color { s == .dark ? FStyle.hex(0xF5F5F5) : FStyle.hex(0x27272A) }
    static func danger(_ s: ColorScheme) -> Color { s == .dark ? FStyle.hex(0x301214) : FStyle.hex(0xFCEBEC) }
    static func dangerFg(_ s: ColorScheme) -> Color { s == .dark ? FStyle.hex(0xFF6467) : FStyle.hex(0xC10007) }
    static func warningFg(_ s: ColorScheme) -> Color { s == .dark ? FStyle.hex(0xFFB900) : FStyle.hex(0xBB4D00) }
    static func subtleStrong(_ s: ColorScheme) -> Color { s == .dark ? FStyle.hex(0x111111) : FStyle.hex(0xFAFAFA) }
}

// MARK: - Button (components/ui/Button.tsx)

struct MThreadButton: View {
    enum Tone { case primary, secondary, danger, text }
    @Environment(\.colorScheme) private var scheme
    let label: String
    var tone: Tone = .secondary
    var fullWidth = true
    var disabled = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(.callout.weight(.medium))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(disabled ? MThread.secondaryFg(scheme) : labelColor)
                .padding(.horizontal, 24)
                .padding(.vertical, 6)
                .frame(maxWidth: fullWidth ? .infinity : nil, minHeight: 44)
                .background(disabled ? MThread.subtleStrong(scheme) : fill, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(MThreadPressStyle())
        .disabled(disabled)
        .opacity(disabled ? 0.5 : 1)
        .accessibilityLabel(label)
    }

    private var fill: Color {
        switch tone {
        case .primary: MThread.primary(scheme)
        case .secondary: MThread.secondary(scheme)
        case .danger: MThread.danger(scheme)
        case .text: .clear
        }
    }
    private var labelColor: Color {
        switch tone {
        case .primary: .white
        case .secondary: MThread.secondaryLabel(scheme)
        case .danger: MThread.dangerFg(scheme)
        case .text: MThread.primaryText(scheme)
        }
    }
}

/// `active:opacity-70`.
struct MThreadPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.7 : 1)
    }
}

/// Carte : `rounded-[20px] border border-border bg-card-alt p-4`.
private struct MThreadCard: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    func body(content: Content) -> some View {
        content
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(MThread.cardAlt(scheme), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(MThread.border(scheme), lineWidth: 1))
    }
}

extension View {
    func mThreadCard() -> some View { modifier(MThreadCard()) }
}

// MARK: - PendingApprovalCard.tsx

private struct TimelineBotThreadKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

public extension EnvironmentValues {
    /// [bots] iPhone bot page: the id of the bot whose home thread is shown. Set, the thread draws
    /// each approval card the design v4 way (MobileBotApprovalItem): the open card in the thread
    /// with Go and Not now, then one gray line once answered. Nil everywhere else.
    var timelineBotThread: String? {
        get { self[TimelineBotThreadKey.self] }
        set { self[TimelineBotThreadKey.self] = newValue }
    }
}

/// [CORE-1] A thread's approval request: ApprovalCard while it waits ("Allow" answers once, More
/// holds "Allow for this session" and "Decline with a note"), then one gray line once answered,
/// the full request a tap away.
struct MobileApprovalCard: View {
    @Environment(\.timelineStore) private var store
    @Environment(\.timelineCanOperateThread) private var canOperate
    @Environment(\.timelineBotThread) private var botThread
    let item: TurnItem
    let callbacks: TurnItemCallbacks
    @State private var responding = false

    var body: some View {
        if let botThread { MobileBotApprovalItem(item: item, callbacks: callbacks, botId: botThread) } else if item.kind.decision != nil { trace } else { card }
    }

    private var title: String { item.kind.title ?? item.kind.name ?? "Approval" }
    private var detail: String? { item.kind.command ?? item.kind.body }

    private var trace: some View {
        ApprovalTraceLine(decision: item.kind.decision, action: detail.map { MobileApprovalCard.firstLine($0) } ?? title,
                          detail: [title, detail ?? ""].filter { !$0.isEmpty }.joined(separator: "\n"), fontSize: 13)
    }

    static func firstLine(_ s: String) -> String {
        s.split(whereSeparator: \.isNewline).first.map(String.init) ?? s
    }

    private var card: some View {
        let live = MobileThreadCards.isLive(item, store)
        let isBot = BotApprovalText.isBotCard(previewPath: item.kind.previewPath)
        return ApprovalCard(
            subject: isBot ? .bot : .command,
            source: item.kind.subagentName,
            message: title,
            command: detail,
            details: [item.kind.reason].compactMap { $0 },
            // Bot card: the screen with the target of the action ringed, while the card waits.
            previewPath: live ? item.kind.previewPath : nil,
            previewTarget: item.kind.previewTarget,
            notice: live ? nil : "The provider process for this request is no longer available. Interrupt or restart the run to continue.",
            disabled: responding || !live || !canOperate || item.kind.requestId == nil,
            footnote: canOperate ? nil : ApprovalWords.cannotRespond // [threads-B2] !canOperateThread
        ) { answer in
            guard let reqId = item.kind.requestId, !responding else { return }
            responding = true
            callbacks.onApprove(reqId, answer.scope.mode, answer.feedback)
        }
        .modifier(MThreadRespondingUnlock(responding: $responding, requestId: item.kind.requestId, store: store))
        // E2E contract (scripts/e2e-user/CONTRACT.md): the pending card and its request id.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fd.approval.card")
        .accessibilityValue(item.kind.requestId ?? "")
    }
}

// MARK: - PendingUserInputCard.tsx

struct MobileUserInputCard: View {
    @ScaledMetric(relativeTo: .callout) private var promptSize: CGFloat = 16
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorScheme) private var scheme
    @Environment(\.timelineStore) private var store
    @Environment(\.timelineCanOperateThread) private var canOperate
    @Environment(\.questionAnswerField) private var answerField // [wave19] QuestionAttachments
    let item: TurnItem
    let callbacks: TurnItemCallbacks
    @State private var collapsed = false
    @State private var selected: String?
    /// Choix d'une question à choix multiples, dans l'ordre des options.
    @State private var picked: Set<String> = []
    @State private var custom = ""
    @State private var responding = false

    private var multi: Bool { item.kind.multiSelect == true }

    private var answer: String? {
        let typed = custom.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.isEmpty { return typed }
        guard multi else { return selected }
        let chosen = (item.kind.options ?? []).filter { picked.contains($0) }
        return chosen.isEmpty ? nil : chosen.joined(separator: ", ")
    }

    var body: some View {
        if !(item.kind.questions ?? []).isEmpty {
            // Plusieurs questions d'un coup.
            MobileUserInputFormCard(item: item)
        } else if let ans = item.kind.answer {
            // Question déjà réglée : question puis réponse (QuestionAnswerHistory).
            VStack(alignment: .leading, spacing: 6) {
                Text(item.kind.prompt ?? "")
                    .font(.subheadline)
                    .foregroundStyle(MThread.secondaryFg(scheme))
                Text(ans.isEmpty ? "Dismissed" : ans)
                    .font(.callout)
                    .foregroundStyle(MThread.fg(scheme))
                // [wave19] Fichiers joints à la réponse.
                ForEach(item.kind.answerAttachments ?? [], id: \.hashBlake3) { file in
                    Label(file.filename, systemImage: file.mime.hasPrefix("image/") ? "photo" : "doc")
                        .font(.subheadline)
                        .foregroundStyle(MThread.secondaryFg(scheme))
                        .accessibilityLabel("Attachment \(file.filename)")
                }
            }
            .mThreadCard()
        } else if collapsed {
            HStack {
                Spacer()
                Button { withAnimation(.easeOut(duration: 0.2)) { collapsed = false } } label: {
                    HStack(spacing: 6) {
                        Text("1 question").font(.subheadline.weight(.medium))
                        Image(systemName: "chevron.up").font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundStyle(MThread.fg(scheme))
                    .padding(.horizontal, 14)
                    .frame(minHeight: 32)
                    .background(.regularMaterial, in: Capsule())
                    .overlay(Capsule().stroke(MThread.border(scheme), lineWidth: 1))
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(MThreadPressStyle())
                .accessibilityLabel("Expand user input, 1 question")
                Spacer()
            }
        } else {
            card
        }
    }

    private var card: some View {
        let live = MobileThreadCards.isLive(item, store)
        let uploading = item.kind.requestId.map { QuestionAnswerAttachments.shared.isUploading($0) } ?? false
        return VStack(alignment: .leading, spacing: 10) {
            if !live { MobileRequestGoneNotice() }
            VStack(alignment: .leading, spacing: 8) {
                MarkdownView(item.kind.prompt ?? "", fontSize: promptSize)
                if multi {
                    // PendingUserInputCard.tsx : indice des questions à choix multiples.
                    Text("Select all that apply")
                        .font(.footnote)
                        .foregroundStyle(MThread.secondaryFg(scheme))
                }
                if let opts = item.kind.options, !opts.isEmpty {
                    VStack(spacing: 0) {
                        ForEach(Array(opts.enumerated()), id: \.element) { idx, opt in
                            if idx > 0 { Rectangle().fill(MThread.borderSubtle(scheme)).frame(height: 1) }
                            optionRow(opt)
                        }
                    }
                    .background(MThread.grouped(scheme), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                // QuestionAttachments.tsx : champ de réponse libre (avec pièces jointes quand l'app le fournit).
                if let answerField, let reqId = item.kind.requestId {
                    answerField(reqId, $custom, responding || !live || !canOperate)
                } else {
                    TextField("Or type a custom answer", text: $custom, axis: .vertical)
                        .font(.body)
                        .lineLimit(1...5)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .background(MThread.grouped(scheme), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .disabled(responding || !live || !canOperate)
                        .accessibilityLabel("Or type a custom answer")
                }
            }
            .padding(.top, 4)
            let controls = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                : AnyLayout(HStackLayout(spacing: 12))
            controls {
                Button { withAnimation(.easeOut(duration: 0.2)) { collapsed = true } } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(MThread.fg(scheme))
                        .frame(width: 44, height: 44)
                        .background(MThread.grouped(scheme), in: Circle())
                }
                .buttonStyle(MThreadPressStyle())
                .accessibilityLabel("Collapse user input")
                MThreadButton(label: "Submit answers", tone: answer != nil ? .primary : .secondary,
                          disabled: responding || uploading || answer == nil || !live || !canOperate) {
                    // A second tap before the button redraws disabled must not send the answer twice (QU1).
                    guard !responding, let reqId = item.kind.requestId, let a = answer else { return }
                    responding = true
                    callbacks.onAnswerQuestion(reqId, a)
                }
            }
            MThreadButton(label: "Dismiss without answering", tone: .text, disabled: responding || uploading || !live || !canOperate) {
                guard !responding, let reqId = item.kind.requestId else { return }
                responding = true
                callbacks.onAnswerQuestion(reqId, "")
            }
            if !canOperate { // [threads-B2] !canOperateThread
                Text("This connection cannot submit answers.")
                    .font(.footnote)
                    .foregroundStyle(MThread.tertiaryFg(scheme))
            }
        }
        .modifier(MThreadRespondingUnlock(responding: $responding, requestId: item.kind.requestId, store: store))
        .mThreadCard()
        // E2E contract: pending question card.
        .accessibilityElement(children: .contain)
        .e2eMarker("fd.question.card", value: item.kind.requestId ?? "")
    }

    private func optionRow(_ opt: String) -> some View {
        let on = multi ? picked.contains(opt) : selected == opt
        return Button {
            Haptics.select()
            if multi {
                if on { picked.remove(opt) } else { picked.insert(opt) }
            } else {
                selected = on ? nil : opt
            }
        } label: {
            HStack(spacing: 12) {
                Text(opt)
                    .font(.callout)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(MThread.fg(scheme))
                    .frame(maxWidth: .infinity, alignment: .leading)
                ZStack {
                    if on {
                        Image(systemName: "checkmark")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(MThread.primaryText(scheme))
                    }
                }
                .frame(width: 24, height: 24)
                .accessibilityHidden(true)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(minHeight: 56)
            .contentShape(Rectangle())
        }
        .buttonStyle(MThreadPressStyle())
        .disabled(responding || !canOperate || !MobileThreadCards.isLive(item, store))
        .accessibilityLabel(opt)
        // Rôle "checkbox" en choix multiples, "radio" sinon ; l'état coché est annoncé.
        .accessibilityValue(multi ? (on ? "checked" : "unchecked") : "")
        .accessibilityAddTraits(on ? [.isSelected] : [])
    }
}

// MARK: - ProposedPlanCard.tsx

struct MobileProposedPlanCard: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.timelineStore) private var store
    let item: TurnItem
    let callbacks: TurnItemCallbacks
    @State private var saving = false
    @State private var prompting = false
    @State private var path = MobilePlanText.initialPath
    @State private var lastPath = MobilePlanText.initialPath
    @State private var result: (title: String, message: String)?

    private var markdown: String { item.kind.markdown ?? "" }
    private var contents: String {
        var s = markdown
        while s.last?.isWhitespace == true { s.removeLast() }
        return s + "\n"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text(MobilePlanText.title(markdown) ?? item.kind.title ?? "Proposed plan")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(MThread.fg(scheme))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityAddTraits(.isHeader)
                MThreadCopyButton(accessibilityLabel: "Copy plan", text: contents)
            }
            MarkdownView(MobilePlanText.stripTitle(markdown), fontSize: 15, onOpenFile: callbacks.onOpenFile)
            HStack {
                MThreadButton(label: saving ? "Saving..." : "Save to workspace", tone: .secondary, fullWidth: false,
                          disabled: saving || store?.activeProject == nil) {
                    path = lastPath
                    prompting = true
                }
                Spacer(minLength: 0)
            }
        }
        .mThreadCard()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fd.plan.card") // E2E contract
        .padding(.bottom, 12)
        .alert("Save plan to workspace", isPresented: $prompting) {
            TextField("plan.md", text: $path)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Cancel", role: .cancel) {}
            Button("Save") { Task { await save(path) } }
        } message: {
            Text("Enter a path relative to the thread's workspace. A file already at that path is replaced.")
        }
        .alert(result?.title ?? "", isPresented: Binding(get: { result != nil }, set: { if !$0 { result = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            if let m = result?.message, !m.isEmpty { Text(m) }
        }
    }

    private func save(_ raw: String) async {
        let relative = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let store, let pid = store.activeProject?.id, !saving else { return }
        if relative.isEmpty {
            result = ("Enter a workspace path", "")
            return
        }
        saving = true
        lastPath = relative
        let outcome = await store.writeWorkspaceFile(projectId: pid, path: relative, content: contents)
        saving = false
        switch outcome {
        case .success(let p): result = ("Plan saved to workspace", p)
        case .failure(let e): result = ("Could not save plan", e.message)
        }
    }
}

/// Titre du plan comme `proposedPlanTitle` (packages/shared/proposedPlanText.ts) : premier titre Markdown.
enum MobilePlanText {
    /// Chemin proposé au départ. En Debug, FONDATION_PLAN_PATH le préremplit (preuves des erreurs d'enregistrement).
    static var initialPath: String {
        #if DEBUG
        if let v = UserDefaults.standard.string(forKey: "FONDATION_PLAN_PATH") ?? ProcessInfo.processInfo.environment["FONDATION_PLAN_PATH"] { return v == "EMPTY" ? "" : v }
        #endif
        return "plan.md"
    }

    static func title(_ md: String) -> String? {
        for line in md.components(separatedBy: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix("#") else { continue }
            let text = t.drop(while: { $0 == "#" }).trimmingCharacters(in: .whitespaces)
            if !text.isEmpty { return text }
        }
        return nil
    }

    /// `stripDisplayedPlanMarkdown` : le titre déjà affiché en tête de carte n'est pas répété.
    static func stripTitle(_ md: String) -> String {
        var lines = md.components(separatedBy: "\n")
        if let i = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("#") }),
           lines[..<i].allSatisfy({ $0.trimmingCharacters(in: .whitespaces).isEmpty }) {
            lines.remove(at: i)
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// CopyTextButton.tsx : 30 x 30, "Copied" pendant 1,2 s.
struct MThreadCopyButton: View {
    @Environment(\.colorScheme) private var scheme
    let accessibilityLabel: String
    let text: String
    @State private var copiedAt: Date?

    var body: some View {
        let copied = copiedAt.map { Date().timeIntervalSince($0) < 1.2 } ?? false
        Button {
            UIPasteboard.general.string = text
            Haptics.success()
            copiedAt = Date()
            Task {
                try? await Task.sleep(for: .milliseconds(1200))
                copiedAt = nil
            }
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .font(.system(size: 14))
                .foregroundStyle(MThread.secondaryFg(scheme))
                .frame(width: 30, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(MThreadPressStyle())
        .disabled(text.isEmpty)
        .accessibilityLabel(copied ? "Copied" : accessibilityLabel)
    }
}

// MARK: - Ligne de commande (thread-work-log.tsx + thread-command-output.tsx)

struct MobileCommandRow: View {
    @Environment(\.colorScheme) private var scheme
    let item: TurnItem
    let output: String?
    let callbacks: TurnItemCallbacks
    @Environment(\.timelineCommandOutputError) private var outputError
    @State private var expanded = false

    /// Tampon du daemon plein (COMMAND_RING_MAX_BYTES) : le début de la sortie est perdu.
    static let ringBytes = 1024 * 1024

    private var failed: Bool { (item.kind.exitCode ?? 0) != 0 }
    private var command: String { item.kind.command ?? "" }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                Haptics.select()
                expanded.toggle()
                if expanded, let cid = item.kind.commandId { callbacks.onFetchCommandOutput(cid) }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: failed ? "xmark.circle" : "terminal")
                        .font(.system(size: 12))
                        .foregroundStyle(failed ? MThread.dangerFg(scheme).opacity(0.7) : MThread.tertiaryFg(scheme))
                        .frame(width: 18)
                    // [chat-ui] Commande en monospace, une ligne repliée ; durée discrète à droite.
                    Text(command)
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundStyle(MThread.secondaryFg(scheme))
                        .lineLimit(expanded ? nil : 1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let ms = item.kind.durationMs, ms >= 1000 || expanded {
                        Text(ms < 1000 ? "\(ms) ms" : String(format: "%.1fs", Double(ms) / 1000))
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(MThread.tertiaryFg(scheme))
                    }
                }
                .padding(.vertical, 5)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(failed ? "\(command), tool call failed" : command)
            .accessibilityHint(expanded ? "Double tap to hide full details. Long press to copy."
                                        : "Double tap to show full details. Long press to copy.")
            .accessibilityAddTraits(.isButton)
            // L'appui long copie directement la ligne (pas de menu). Moins coûteux qu'un contextMenu par ligne.
            .simultaneousGesture(LongPressGesture(minimumDuration: 0.5).onEnded { _ in
                UIPasteboard.general.string = command
                Haptics.tap()
            })
            if expanded { outputView.padding(.leading, 26) }
        }
    }

    @ViewBuilder
    private var outputView: some View {
        if let text = output, !text.isEmpty {
            // Hors du ScrollView : la sortie est ancrée en bas, la note resterait sinon hors écran.
            if text.utf8.count >= Self.ringBytes - 4 {
                Text("Earlier output not shown")
                    .font(.system(size: 10))
                    .foregroundStyle(MThread.secondaryFg(scheme))
                    .padding(.top, 6)
            }
            // [chat-ui] Sortie dans un panneau arrondi : hauteur plafonnée (ancrée en bas), copie en haut à droite,
            // code de sortie quand il n'est pas nul.
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    Text(text)
                        .font(.system(size: 11.5, design: .monospaced))
                        .lineSpacing(2)
                        .foregroundStyle(MThread.secondaryFg(scheme))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 10)
                .padding(.top, 10)
                .padding(.bottom, failed ? 4 : 10)
                if failed, let code = item.kind.exitCode {
                    Text("Exit code \(code)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(MThread.dangerFg(scheme).opacity(0.8))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .padding(.bottom, 10)
                }
            }
            .defaultScrollAnchor(.bottom)
            .frame(maxHeight: 220)
            .fixedSize(horizontal: false, vertical: true)
            .background(Color.primary.opacity(scheme == .dark ? 0.06 : 0.04))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(alignment: .topTrailing) { MThreadCopyButton(accessibilityLabel: "Copy output", text: text).padding(2) }
            .padding(.top, 6)
        } else {
            // null = pas encore reçu ; vide = commande finie sans sortie.
            let err = item.kind.commandId.flatMap { outputError($0) }
            // [ios-parity2] « Output is no longer available. » : sortie perdue au redémarrage du daemon.
            let gone = err.flatMap { e in e.hasPrefix(FondationStoreViewModel.commandOutputGonePrefix)
                ? Int64(e.dropFirst(FondationStoreViewModel.commandOutputGonePrefix.count)) : nil }
            Text(gone.map { item.createdAtMs < $0 ? "Output is no longer available." : "No output." }
                 ?? err.map { "Couldn't load output: \($0)" } ?? (output == nil ? "Loading output…" : "No output."))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(MThread.secondaryFg(scheme))
                .padding(.top, 6)
        }
    }
}

// MARK: - Écriture d'un fichier du projet avec le résultat (pour "Plan saved to workspace" / "Could not save plan")

struct WorkspaceWriteError: Error { let message: String }

extension FondationStoreViewModel {
    func writeWorkspaceFile(projectId: String, path: String, content: String) async -> Result<String, WorkspaceWriteError> {
        var req = URLRequest(url: baseURL.appendingPathComponent("api/projects/\(projectId)/file"))
        req.httpMethod = "PUT"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["path": path, "content": content])
        do {
            let (data, resp) = try await daemonData(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(code) else {
                let body = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return .failure(WorkspaceWriteError(message: body.isEmpty ? "HTTP \(code)" : body))
            }
            return .success(path)
        } catch {
            return .failure(WorkspaceWriteError(message: error.localizedDescription))
        }
    }
}

// MARK: - Aiguillage depuis TurnItemRow

/// Requête dont le processus fournisseur n'attend plus de réponse.
struct MobileRequestGoneNotice: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        Text("The provider process for this request is no longer available. Interrupt or restart the run to continue.")
            .font(.system(size: 14))
            .lineSpacing(3)
            .foregroundStyle(MThread.secondaryFg(scheme))
    }
}

enum MobileThreadCards {
    /// Le run de la requête attend encore une réponse. Sans page chargée (aperçus), on suppose que oui.
    @MainActor
    static func isLive(_ item: TurnItem, _ store: FondationStoreViewModel?) -> Bool {
        guard let page = store?.currentPage, page.thread.id == item.threadId else { return true }
        return page.thread.runState.isAwaitingInput && page.thread.runState.runId == item.runId
    }

    static func handles(_ type: String) -> Bool {
        switch type {
        case "approval_request", "user_input_request", "proposed_plan", "command_execution": true
        default: false
        }
    }

    @ViewBuilder
    static func card(item: TurnItem, output: String?, callbacks: TurnItemCallbacks) -> some View {
        switch item.kind.type {
        case "approval_request": MobileApprovalCard(item: item, callbacks: callbacks)
        case "user_input_request": MobileUserInputCard(item: item, callbacks: callbacks)
        case "proposed_plan": MobileProposedPlanCard(item: item, callbacks: callbacks)
        default: MobileCommandRow(item: item, output: output, callbacks: callbacks)
        }
    }
}

/// Gives a card its buttons back when its answer did not land: at once when the store reports the
/// failure for this request (with the reason under the buttons), else after a while without news,
/// so a lost reply never leaves the card greyed out and the agent stuck.
struct MThreadRespondingUnlock: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    @Binding var responding: Bool
    let requestId: String?
    let store: FondationStoreViewModel?
    @State private var failure: String?

    func body(content: Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            content
            if let failure {
                Label(failure, systemImage: "exclamationmark.triangle")
                    .font(.system(size: 12))
                    .foregroundStyle(MThread.dangerFg(scheme))
                    .transition(.opacity)
                    .accessibilityAddTraits(.updatesFrequently)
            }
        }
        .onChange(of: store?.actionFailure?.id) { _, _ in
            guard let f = store?.actionFailure, let requestId, f.requestId == requestId else { return }
            withAnimation(.easeOut(duration: 0.2)) {
                responding = false
                failure = "\(f.title). \(f.message)"
            }
        }
        .task(id: responding) {
            guard responding else { return }
            withAnimation(.easeOut(duration: 0.2)) { failure = nil }
            try? await Task.sleep(for: .seconds(15))
            guard !Task.isCancelled, responding else { return }
            withAnimation(.easeOut(duration: 0.2)) {
                responding = false
                failure = "No answer from your Mac yet. Try again."
            }
        }
    }
}
#endif
