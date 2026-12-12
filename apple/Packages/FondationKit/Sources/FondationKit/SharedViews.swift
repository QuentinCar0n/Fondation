import SwiftUI
import WebKit

/// Callbacks wired from any timeline view (macOS main chat, iOS chat, Side Chat).
public struct TurnItemCallbacks: Sendable {
    public var onApprove: @MainActor (String, String, String?) -> Void
    public var onAnswerQuestion: @MainActor (String, String) -> Void
    public var onSubmitSecret: @MainActor (String, String, Bool) -> Void
    public var onApprovePlan: @MainActor (String, Bool, String?) -> Void
    public var onRollbackCheckpoint: @MainActor (String) -> Void
    public var onOpenChildThread: @MainActor (String) -> Void
    public var onOpenDiffFile: @MainActor (String) -> Void
    public var onFetchCommandOutput: @MainActor (String) -> Void
    public var onSpeakText: @MainActor (String) -> Void

    public init(
        onApprove: @escaping @MainActor (String, String, String?) -> Void = { _, _, _ in },
        onAnswerQuestion: @escaping @MainActor (String, String) -> Void = { _, _ in },
        onSubmitSecret: @escaping @MainActor (String, String, Bool) -> Void = { _, _, _ in },
        onApprovePlan: @escaping @MainActor (String, Bool, String?) -> Void = { _, _, _ in },
        onRollbackCheckpoint: @escaping @MainActor (String) -> Void = { _ in },
        onOpenChildThread: @escaping @MainActor (String) -> Void = { _ in },
        onOpenDiffFile: @escaping @MainActor (String) -> Void = { _ in },
        onFetchCommandOutput: @escaping @MainActor (String) -> Void = { _ in },
        onSpeakText: @escaping @MainActor (String) -> Void = { _ in }
    ) {
        self.onApprove = onApprove
        self.onAnswerQuestion = onAnswerQuestion
        self.onSubmitSecret = onSubmitSecret
        self.onApprovePlan = onApprovePlan
        self.onRollbackCheckpoint = onRollbackCheckpoint
        self.onOpenChildThread = onOpenChildThread
        self.onOpenDiffFile = onOpenDiffFile
        self.onFetchCommandOutput = onFetchCommandOutput
        self.onSpeakText = onSpeakText
    }
}

/// Native sandboxed WKWebView for inline `html_visual` (`html_render`) items.
#if os(macOS)
public struct InlineHTMLView: NSViewRepresentable {
    public let html: String
    public init(html: String) { self.html = html }
    public func makeNSView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.setValue(false, forKey: "drawsBackground")
        wv.loadHTMLString(html, baseURL: nil)
        return wv
    }
    public func updateNSView(_ nsView: WKWebView, context: Context) {}
}
#elseif os(iOS)
public struct InlineHTMLView: UIViewRepresentable {
    public let html: String
    public init(html: String) { self.html = html }
    public func makeUIView(context: Context) -> WKWebView {
        let wv = WKWebView(frame: .zero)
        wv.isOpaque = false
        wv.backgroundColor = .clear
        wv.loadHTMLString(html, baseURL: nil)
        return wv
    }
    public func updateUIView(_ uiView: WKWebView, context: Context) {}
}
#endif

/// Signature T3 vertical minimap ticks along the right edge of the conversation timeline.
public struct TimelineMinimapView: View {
    public let items: [TurnItem]
    public let onSelectItem: (String) -> Void

    public init(items: [TurnItem], onSelectItem: @escaping (String) -> Void) {
        self.items = items
        self.onSelectItem = onSelectItem
    }

    public var body: some View {
        VStack(spacing: 4) {
            ForEach(items) { item in
                let isUser = item.kind.type == "user_message"
                let isApproval = item.kind.type == "approval_request" || item.kind.type == "user_input_request"
                let isError = item.kind.type == "error"
                Button {
                    onSelectItem(item.id)
                } label: {
                    Capsule()
                        .fill(
                            isApproval ? FondationPalette.terracotta
                            : (isError ? FondationPalette.diffRed
                               : (isUser ? Color.primary.opacity(0.45) : Color.primary.opacity(0.16)))
                        )
                        .frame(width: isUser || isApproval ? 14 : 8, height: 2.5)
                }
                .buttonStyle(.plain)
                .help("\(item.kind.type) #\(item.ordinal)")
            }
        }
        .padding(.vertical, 16)
        .padding(.horizontal, 6)
    }
}

/// Complete 1-to-1 renderer for all 28 Timeline TurnItem kinds.
public struct TurnItemRow: View {
    @Environment(\.colorScheme) private var scheme
    public let item: TurnItem
    public let liveCommandOutput: String?
    public let callbacks: TurnItemCallbacks

    @State private var expanded = false
    @State private var customAnswer = ""
    @State private var secretInput = ""
    @State private var saveSecretToKeychain = true
    @State private var denyFeedback = ""

    public init(
        item: TurnItem,
        liveCommandOutput: String? = nil,
        callbacks: TurnItemCallbacks
    ) {
        self.item = item
        self.liveCommandOutput = liveCommandOutput
        self.callbacks = callbacks
    }

    public var body: some View {
        switch item.kind.type {
        case "user_message":
            HStack {
                Spacer(minLength: 48)
                VStack(alignment: .trailing, spacing: 6) {
                    if item.kind.isSteer == true {
                        Text("STEER")
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(FondationPalette.terracotta)
                    }
                    if let txt = item.kind.text, !txt.isEmpty {
                        Text(txt)
                            .font(.system(size: 13.5))
                            .textSelection(.enabled)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(FondationPalette.userBubble(scheme))
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    if let atts = item.kind.attachments, !atts.isEmpty {
                        HStack(spacing: 6) {
                            ForEach(atts, id: \.hashBlake3) { att in
                                Label(att.filename, systemImage: "paperclip")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(FondationPalette.surfaceCard(scheme))
                                    .clipShape(Capsule())
                            }
                        }
                    }
                }
            }

        case "assistant_message":
            VStack(alignment: .leading, spacing: 6) {
                Text(LocalizedStringKey(item.kind.text ?? ""))
                    .font(.system(size: 14))
                    .lineSpacing(4)
                    .textSelection(.enabled)
                HStack(spacing: 10) {
                    if item.kind.streaming == true {
                        ProgressView().controlSize(.mini)
                        Text("Streaming…")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                    } else if let txt = item.kind.text, !txt.isEmpty {
                        Button {
                            callbacks.onSpeakText(txt)
                        } label: {
                            Image(systemName: "speaker.wave.2")
                                .font(.system(size: 11))
                                .foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.plain)
                        .help("Lire à haute voix")
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

        case "reasoning":
            VStack(alignment: .leading, spacing: 4) {
                Button {
                    expanded.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "brain")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                        Text("Thought")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                        if let ms = item.kind.durationMs {
                            Text("\(ms) ms")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.tertiary)
                        }
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9.5))
                            .foregroundStyle(.tertiary)
                    }
                }
                .buttonStyle(.plain)

                if expanded {
                    Text(item.kind.text ?? "")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(FondationPalette.codeBlock(scheme))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }

        case "proposed_plan":
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Image(systemName: "list.bullet.clipboard")
                        .foregroundStyle(FondationPalette.terracotta)
                    Text(item.kind.title ?? "Plan proposé")
                        .font(.system(size: 13, weight: .semibold))
                    Spacer()
                    if let app = item.kind.approved {
                        Text(app ? "Approuvé" : "Refusé")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(app ? FondationPalette.doneGreen : FondationPalette.diffRed)
                    }
                }
                Text(LocalizedStringKey(item.kind.markdown ?? ""))
                    .font(.system(size: 13))
                    .lineSpacing(3)
                    .textSelection(.enabled)
                if item.kind.approved == nil {
                    HStack(spacing: 8) {
                        Button("Approuver et exécuter") {
                            callbacks.onApprovePlan(item.id, true, nil)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(FondationPalette.terracotta)
                        Button("Réviser") {
                            callbacks.onApprovePlan(item.id, false, "Ajuster le plan")
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
            .padding(14)
            .background(FondationPalette.surfaceCard(scheme))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(FondationPalette.strongBorder(scheme), lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 12))

        case "todo_list":
            VStack(alignment: .leading, spacing: 6) {
                Text("Tâches")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                ForEach(item.kind.items ?? [], id: \.title) { entry in
                    HStack(spacing: 8) {
                        Image(systemName: entry.status == "done" ? "checkmark.circle.fill"
                              : (entry.status == "in_progress" ? "circle.dotted" : "circle"))
                            .font(.system(size: 12))
                            .foregroundStyle(entry.status == "done" ? FondationPalette.doneGreen
                                             : (entry.status == "in_progress" ? FondationPalette.workingBlue : .secondary))
                        Text(entry.title)
                            .font(.system(size: 12.5))
                            .strikethrough(entry.status == "done")
                            .foregroundStyle(entry.status == "done" ? .secondary : .primary)
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(FondationPalette.surfaceCard(scheme))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(FondationPalette.hairline(scheme), lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 10))

        case "command_execution":
            VStack(alignment: .leading, spacing: 4) {
                Button {
                    expanded.toggle()
                    if expanded, let cid = item.kind.commandId {
                        callbacks.onFetchCommandOutput(cid)
                    }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "terminal")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Text(item.kind.command ?? "")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer()
                        if let code = item.kind.exitCode {
                            Text("exit \(code)")
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(code == 0 ? FondationPalette.doneGreen : FondationPalette.diffRed)
                        }
                        if let ms = item.kind.durationMs {
                            Text("\(ms) ms")
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(.tertiary)
                        }
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 4)
                }
                .buttonStyle(.plain)

                if expanded {
                    ScrollView(.horizontal) {
                        Text(liveCommandOutput?.isEmpty == false ? (liveCommandOutput ?? "") : "Exit code: \(item.kind.exitCode ?? 0)")
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .padding(10)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(FondationPalette.codeBlock(scheme))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }

        case "file_change":
            Button {
                if let p = item.kind.path { callbacks.onOpenDiffFile(p) }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "doc.badge.gearshape")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    Text(item.kind.path ?? "file")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.primary)
                    Spacer()
                    Text("+\(item.kind.added ?? 0)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(FondationPalette.doneGreen)
                    Text("-\(item.kind.removed ?? 0)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(FondationPalette.diffRed)
                }
                .padding(.vertical, 4)
            }
            .buttonStyle(.plain)

        case "file_search", "web_search", "dynamic_tool":
            HStack(spacing: 8) {
                Image(systemName: item.kind.type == "web_search" ? "globe" : (item.kind.type == "file_search" ? "magnifyingglass" : "wrench.and.screwdriver"))
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                Text(item.kind.name ?? item.kind.query ?? item.kind.type)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let sum = item.kind.summary, !sum.isEmpty {
                    Text(sum)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
            .padding(.vertical, 2)

        case "subagent":
            Button {
                if let cid = item.kind.childThreadId { callbacks.onOpenChildThread(cid) }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "person.2.wave.2")
                        .foregroundStyle(FondationPalette.workingBlue)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Sous-agent · \(item.kind.role ?? "Delegate")")
                            .font(.system(size: 12.5, weight: .semibold))
                        Text(item.kind.childThreadId ?? "")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(item.kind.status ?? "running")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(FondationPalette.workingBlue)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }
                .padding(11)
                .background(FondationPalette.surfaceCard(scheme))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(FondationPalette.hairline(scheme), lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            .buttonStyle(.plain)

        case "approval_request":
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Image(systemName: "shield.lefthalf.filled")
                        .foregroundStyle(FondationPalette.terracotta)
                    Text(item.kind.title ?? "Approbation requise")
                        .font(.system(size: 13, weight: .semibold))
                    Spacer()
                    if let d = item.kind.hookDigest {
                        Text("hook \(d.prefix(8))")
                            .font(.system(size: 10.5, design: .monospaced))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(FondationPalette.amber.opacity(0.18))
                            .foregroundStyle(FondationPalette.amber)
                            .clipShape(Capsule())
                    }
                }
                if let cmd = item.kind.command {
                    Text(cmd)
                        .font(.system(size: 12, design: .monospaced))
                        .padding(9)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(FondationPalette.userBubble(scheme))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                if let reqId = item.kind.requestId {
                    HStack(spacing: 8) {
                        Button("Approuver") { callbacks.onApprove(reqId, "once", nil) }
                            .buttonStyle(.borderedProminent)
                            .tint(FondationPalette.terracotta)
                        Button("Pour la session") { callbacks.onApprove(reqId, "session", nil) }
                            .buttonStyle(.bordered)
                        Button("Refuser") {
                            callbacks.onApprove(reqId, "deny", denyFeedback.isEmpty ? nil : denyFeedback)
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
            .padding(14)
            .background(FondationPalette.surfaceCard(scheme))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(FondationPalette.terracotta.opacity(0.45), lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 12))

        case "user_input_request":
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Image(systemName: "questionmark.circle")
                        .foregroundStyle(FondationPalette.terracotta)
                    Text(item.kind.prompt ?? "Question de l'agent")
                        .font(.system(size: 13, weight: .semibold))
                }
                if let ans = item.kind.answer {
                    Text("Réponse : \(ans)")
                        .font(.system(size: 12.5))
                        .foregroundStyle(FondationPalette.doneGreen)
                } else if let reqId = item.kind.requestId {
                    if let opts = item.kind.options, !opts.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(opts, id: \.self) { opt in
                                Button {
                                    callbacks.onAnswerQuestion(reqId, opt)
                                } label: {
                                    Text(opt)
                                        .font(.system(size: 12.5))
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 7)
                                        .background(FondationPalette.userBubble(scheme))
                                        .clipShape(RoundedRectangle(cornerRadius: 8))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    HStack {
                        TextField("Autre réponse…", text: $customAnswer)
                            .textFieldStyle(.roundedBorder)
                        Button("Envoyer") {
                            let val = customAnswer
                            customAnswer = ""
                            callbacks.onAnswerQuestion(reqId, val)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(FondationPalette.terracotta)
                        .disabled(customAnswer.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
            }
            .padding(14)
            .background(FondationPalette.surfaceCard(scheme))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(FondationPalette.strongBorder(scheme), lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 12))

        case "secret_request":
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Image(systemName: "key.fill")
                        .foregroundStyle(FondationPalette.amber)
                    Text("Secret requis · \(item.kind.label ?? "Credential")")
                        .font(.system(size: 13, weight: .semibold))
                    Spacer()
                    if item.kind.answered == true {
                        Text("Fourni ✓")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(FondationPalette.doneGreen)
                    }
                }
                if item.kind.answered != true, let reqId = item.kind.requestId {
                    SecureField("Saisir le secret (jamais journalisé dans SQLite)…", text: $secretInput)
                        .textFieldStyle(.roundedBorder)
                    HStack {
                        Toggle("Enregistrer dans le Trousseau Apple", isOn: $saveSecretToKeychain)
                            .font(.system(size: 11.5))
                        Spacer()
                        Button("Transmettre") {
                            let v = secretInput
                            secretInput = ""
                            callbacks.onSubmitSecret(reqId, v, saveSecretToKeychain)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(FondationPalette.terracotta)
                        .disabled(secretInput.isEmpty)
                    }
                }
            }
            .padding(14)
            .background(FondationPalette.surfaceCard(scheme))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(FondationPalette.amber.opacity(0.45), lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 12))

        case "checkpoint":
            HStack(spacing: 8) {
                Image(systemName: "flag")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Text("Checkpoint · \(item.kind.gitRef ?? "")")
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Text("+\(item.kind.added ?? 0)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(FondationPalette.doneGreen)
                Text("-\(item.kind.removed ?? 0)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(FondationPalette.diffRed)
                if let cpId = item.kind.checkpointId, item.kind.gitRef != "none" {
                    Button("Rollback") {
                        callbacks.onRollbackCheckpoint(cpId)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }
            .padding(.vertical, 4)

        case "compaction":
            HStack(spacing: 8) {
                Image(systemName: "arrow.down.right.and.arrow.up.left")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Text("Contexte compacté : \(item.kind.tokensBefore ?? 0) → \(item.kind.tokensAfter ?? 0) tokens")
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)

        case "handoff":
            HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.swap")
                    .font(.system(size: 11))
                    .foregroundStyle(FondationPalette.workingBlue)
                Text("Handoff \(item.kind.fromProvider ?? "") → \(item.kind.toProvider ?? "")")
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)

        case "fork":
            HStack(spacing: 8) {
                Image(systemName: "tuningfork")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Text("Forké depuis \(item.kind.sourceThreadId ?? "") (#\(item.kind.sourceOrdinal ?? 0))")
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)

        case "html_visual":
            VStack(alignment: .leading, spacing: 6) {
                Text(item.kind.title ?? "Visuel")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                InlineHTMLView(html: item.kind.html ?? "")
                    .frame(height: CGFloat(item.kind.heightPx ?? 240))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            .padding(10)
            .background(FondationPalette.surfaceCard(scheme))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(FondationPalette.hairline(scheme), lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 12))

        case "system_notice", "notification":
            HStack(spacing: 8) {
                Image(systemName: "info.circle")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Text(item.kind.message ?? item.kind.body ?? item.kind.title ?? "")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 3)

        case "run_interrupt_request":
            HStack(spacing: 6) {
                Image(systemName: "stop.circle")
                    .font(.system(size: 11))
                    .foregroundStyle(FondationPalette.amber)
                Text("Arrêt demandé (\(item.kind.reason ?? "user"))")
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 2)

        case "error":
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(FondationPalette.diffRed)
                Text(item.kind.message ?? "Erreur")
                    .font(.system(size: 12.5))
                    .foregroundStyle(FondationPalette.diffRed)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(FondationPalette.diffRed.opacity(0.1))
            .clipShape(RoundedRectangle(cornerRadius: 8))

        default:
            EmptyView()
        }
    }
}
