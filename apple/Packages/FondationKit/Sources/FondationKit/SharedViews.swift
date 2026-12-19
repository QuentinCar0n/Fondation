import SwiftUI
import WebKit
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#endif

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
    /// "Edit from here" confirmé : remettre `request.text` dans le composer et appeler
    /// `store.editFromHere(request)` (restaure les fichiers si `mode == .revertFiles`).
    public var onEditFromHere: @MainActor (EditFromHereRequest) -> Void
    /// "Fork from this response" : id de l'item assistant (voir `store.forkFromItem`).
    public var onFork: @MainActor (String) -> Void
    /// "Reply to this response" : texte cité de la réponse, à afficher en chip dans le composer.
    public var onReply: @MainActor (String) -> Void
    /// Lien Markdown vers un fichier (chemin relatif ou absolu, éventuellement `:ligne`).
    public var onOpenFile: @MainActor (String) -> Void
    /// Réponse aux cartes de demande T3 (`TimelineRequestAction`) : feedback, handoff, lien.
    public var onRequestAction: @MainActor (TimelineRequestAction) -> Void
    /// App MCP : "Send this message" accepté -> envoyer ce texte comme message du thread (T3).
    /// nil : repli, le texte va dans le composer.
    public var onSendMessage: (@MainActor (String) -> Void)?
    /// [ios-threads] Même réponse, attendue : nil si elle a abouti, sinon le message d'erreur du démon
    /// ("" : aucun message, la carte affiche le texte générique de T3). nil : `onRequestAction` seul.
    public var onRequestActionChecked: (@MainActor (TimelineRequestAction) async -> String?)?

    public init(
        onApprove: @escaping @MainActor (String, String, String?) -> Void = { _, _, _ in },
        onAnswerQuestion: @escaping @MainActor (String, String) -> Void = { _, _ in },
        onSubmitSecret: @escaping @MainActor (String, String, Bool) -> Void = { _, _, _ in },
        onApprovePlan: @escaping @MainActor (String, Bool, String?) -> Void = { _, _, _ in },
        onRollbackCheckpoint: @escaping @MainActor (String) -> Void = { _ in },
        onOpenChildThread: @escaping @MainActor (String) -> Void = { _ in },
        onOpenDiffFile: @escaping @MainActor (String) -> Void = { _ in },
        onFetchCommandOutput: @escaping @MainActor (String) -> Void = { _ in },
        onSpeakText: @escaping @MainActor (String) -> Void = { _ in },
        onEditFromHere: @escaping @MainActor (EditFromHereRequest) -> Void = { _ in },
        onFork: @escaping @MainActor (String) -> Void = { _ in },
        onReply: @escaping @MainActor (String) -> Void = { _ in },
        onRequestAction: @escaping @MainActor (TimelineRequestAction) -> Void = { _ in },
        onOpenFile: @escaping @MainActor (String) -> Void = { _ in },
        onSendMessage: (@MainActor (String) -> Void)? = nil,
        onRequestActionChecked: (@MainActor (TimelineRequestAction) async -> String?)? = nil
    ) {
        self.onSendMessage = onSendMessage
        self.onRequestActionChecked = onRequestActionChecked
        self.onRequestAction = onRequestAction
        self.onEditFromHere = onEditFromHere
        self.onFork = onFork
        self.onReply = onReply
        self.onOpenFile = onOpenFile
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

/// Une ligne de la timeline telle que la minimap la représente : un repère par ligne affichée
/// (message, réponse, pli "Worked for", carte), pour que la bande "à l'écran" couvre exactement
/// les repères des lignes visibles.
public struct TimelineMinimapEntry: Identifiable, Equatable, Sendable {
    public enum Kind: Sendable, Equatable { case user, assistant, work, attention, error, other }
    public let id: String
    public let kind: Kind
    /// Texte affiché au survol : le message utilisateur entier sur une ligne, la première ligne
    /// d'une réponse.
    public let preview: String
    /// Provider de la réponse (`driverKind`), pour sa marque dans l'aperçu.
    public let driverKind: String?

    public init(id: String, kind: Kind, preview: String, driverKind: String? = nil) {
        self.id = id
        self.kind = kind
        self.preview = preview
        self.driverKind = driverKind
    }

    /// Première ligne non vide d'un texte, sans marqueurs Markdown de tête.
    public static func firstLine(_ text: String?) -> String {
        let line = (text ?? "").split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? ""
        let stripped = line.drop { "#>*-` ".contains($0) }.filter { $0 != "`" && $0 != "*" }
        return String(stripped.prefix(120))
    }
}

/// Comment la minimap demande un défilement.
public enum TimelineMinimapJump: Sendable { case click, scrub, step }

/// Signature T3 vertical minimap ticks along the left edge of the conversation timeline.
/// Un repère par ligne de la timeline ; la bande grise est le seul indicateur de position et couvre
/// les repères des lignes à l'écran. Clic : saut ; glisser : défilement continu ; survol : aperçu ;
/// chevrons : message utilisateur précédent ou suivant.
/// Quand les repères ne tiennent pas, un échantillon garde d'abord les messages utilisateur et les
/// cartes à traiter, et la bande se cale sur les repères échantillonnés à l'écran.
public struct TimelineMinimapView: View {
    public let entries: [TimelineMinimapEntry]
    public let visibleIds: Set<String>
    public let maxHeight: CGFloat
    public let onSelect: (String, TimelineMinimapJump) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hover: Int?
    @State private var scrub: Int?
    /// Dernier saut des chevrons, quand rien n'est à l'écran.
    @State private var current: Int?

    public init(entries: [TimelineMinimapEntry], visibleIds: Set<String> = [], maxHeight: CGFloat = .infinity,
                onSelect: @escaping (String, TimelineMinimapJump) -> Void) {
        self.entries = entries
        self.visibleIds = visibleIds
        self.maxHeight = maxHeight
        self.onSelect = onSelect
    }

    private static let chevron: CGFloat = 12
    private static let chrome: CGFloat = 2 * (chevron + 6) + 16
    private static let railWidth: CGFloat = 20

    private static func isKey(_ k: TimelineMinimapEntry.Kind) -> Bool { k == .user || k == .attention || k == .error }

    /// Indices (dans `entries`, croissants) des repères dessinés : tous s'ils tiennent, sinon un
    /// échantillon régulier qui garde en priorité les messages utilisateur et les cartes à traiter.
    static func sample(_ entries: [TimelineMinimapEntry], room: Int) -> [Int] {
        let n = entries.count
        guard n > room, room > 0 else { return Array(0..<n) }
        let key = entries.indices.filter { isKey(entries[$0].kind) }
        if key.count >= room {
            let step = Double(key.count) / Double(room)
            return Array(Set((0..<room).map { key[min(key.count - 1, Int(Double($0) * step))] })).sorted()
        }
        var keep = Set(key)
        let others = entries.indices.filter { !isKey(entries[$0].kind) }
        let free = room - key.count
        if free > 0, !others.isEmpty {
            let step = Double(others.count) / Double(free)
            for k in 0..<free { keep.insert(others[min(others.count - 1, Int(Double(k) * step))]) }
        }
        return keep.sorted()
    }

    private var userIndices: [Int] { entries.indices.filter { entries[$0].kind == .user } }

    private func step(_ delta: Int, visible: ClosedRange<Int>?) {
        let users = userIndices
        guard !users.isEmpty else { return }
        let target: Int?
        if let v = visible {
            target = delta < 0 ? users.last { $0 < v.lowerBound } : users.first { $0 > v.lowerBound }
        } else if let c = current {
            target = delta < 0 ? users.last { $0 < c } : users.first { $0 > c }
        } else {
            target = delta < 0 ? users.last : users.first
        }
        guard let t = target else { return }
        current = t
        onSelect(entries[t].id, .step)
    }

    public var body: some View {
        let fit = (maxHeight - Self.chrome) / CGFloat(max(entries.count, 1))
        let pitch = min(7, max(3, fit.isFinite ? fit : 7))
        let room = max(1, Int(((maxHeight - Self.chrome) / pitch).rounded(.down)))
        let shown = Self.sample(entries, room: maxHeight.isFinite ? room : entries.count)
        let onScreen = entries.indices.filter { visibleIds.contains(entries[$0].id) }
        let visible: ClosedRange<Int>? = onScreen.first.map { $0...(onScreen.last ?? $0) }
        // Repères dessinés dont la ligne est dans la plage à l'écran.
        let bandTicks = visible.map { v in shown.indices.filter { v.contains(shown[$0]) } } ?? []
        VStack(spacing: 6) {
            chevronButton("chevron.up", "Previous message") { step(-1, visible: visible) }
            ZStack(alignment: .topLeading) {
                band(shown: shown, bandTicks: bandTicks, visible: visible, pitch: pitch)
                VStack(spacing: 0) {
                    ForEach(Array(shown.enumerated()), id: \.element) { k, i in
                        tick(entries[i], inBand: bandTicks.contains(k), hovered: hover == k || scrub == k, pitch: pitch)
                    }
                }
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let p): hover = Self.index(at: p.y, pitch: pitch, count: shown.count)
                    case .ended: hover = nil
                    }
                }
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { g in
                        let k = Self.index(at: g.location.y, pitch: pitch, count: shown.count)
                        hover = k
                        guard scrub != nil || abs(g.translation.height) > 3 else { return }
                        if scrub != k, let k { scrub = k; onSelect(entries[shown[k]].id, .scrub) }
                    }
                    .onEnded { g in
                        if scrub == nil, let k = Self.index(at: g.location.y, pitch: pitch, count: shown.count) {
                            onSelect(entries[shown[k]].id, .click)
                        }
                        scrub = nil
                    })
                .overlay(alignment: .topLeading) {
                    // Aperçu au survol : carte à droite du repère, qui suit le pointeur le long du rail.
                    TimelineMinimapPreviewLayer(entries: entries, hovered: hover.flatMap { shown.indices.contains($0) ? $0 : nil },
                                                shown: shown, pitch: pitch, railWidth: Self.railWidth)
                }
            }
            .frame(width: Self.railWidth, height: CGFloat(shown.count) * pitch, alignment: .top)
            chevronButton("chevron.down", "Next message") { step(1, visible: visible) }
        }
        .padding(.vertical, 8)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Thread minimap")
    }

    private static func index(at y: CGFloat, pitch: CGFloat, count: Int) -> Int? {
        guard count > 0 else { return nil }
        return min(max(Int((y / pitch).rounded(.down)), 0), count - 1)
    }

    /// Bande "à l'écran" : de la première à la dernière ligne visible. Sans repère dessiné dans la
    /// plage (échantillon), une fine bande à la position interpolée.
    @ViewBuilder
    private func band(shown: [Int], bandTicks: [Int], visible: ClosedRange<Int>?, pitch: CGFloat) -> some View {
        if let v = visible {
            let span: (top: CGFloat, height: CGFloat) = {
                if let a = bandTicks.first, let b = bandTicks.last {
                    return (CGFloat(a) * pitch, CGFloat(b - a + 1) * pitch)
                }
                // Position interpolée entre les deux repères qui encadrent la plage.
                let after = shown.firstIndex { $0 > v.upperBound } ?? shown.count
                return (max(0, CGFloat(after) * pitch - pitch / 2), pitch)
            }()
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .fill(Color.primary.opacity(0.09))
                .overlay(RoundedRectangle(cornerRadius: 3, style: .continuous).strokeBorder(Color.primary.opacity(0.22), lineWidth: 1))
                .frame(width: Self.railWidth, height: span.height + 4)
                .offset(y: span.top - 2)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private func tick(_ e: TimelineMinimapEntry, inBand: Bool, hovered: Bool, pitch: CGFloat) -> some View {
        let color: Color = switch e.kind {
        case .attention: FondationPalette.terracotta
        case .error: FondationPalette.diffRed
        case .user: Color.primary.opacity(hovered ? 1 : (inBand ? 0.85 : 0.4))
        default: Color.primary.opacity(hovered ? 0.8 : (inBand ? 0.45 : 0.18))
        }
        let width: CGFloat = switch e.kind {
        case .user, .attention, .error: 12
        case .work: 5
        default: 8
        }
        let height = min(2.5, pitch * 0.6)
        // Survolé : plus long et plus vif, sans changer la hauteur de la ligne (pas de décalage).
        return Capsule()
            .fill(color)
            .frame(width: hovered ? min(Self.railWidth, width + 8) : width, height: hovered ? min(3, pitch * 0.7) : height)
            .shadow(color: hovered ? color.opacity(0.5) : .clear, radius: hovered ? 3 : 0)
            .animation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.78), value: hovered)
            .frame(width: Self.railWidth, height: pitch)
            .accessibilityElement()
            .accessibilityLabel(e.accessibilityText)
            .accessibilityHint("Scrolls the conversation to this message")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { onSelect(e.id, .click) }
    }

    private func chevronButton(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 8, weight: .semibold)).frame(width: 14, height: Self.chevron)
                .frame(width: Self.railWidth).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.tertiary)
        .disabled(!entries.contains { $0.kind == .user })
        .help(label)
        .accessibilityLabel(label)
    }
}

/// Contexte de la timeline pour les actions de message : tour en cours, checkpoints réels.
public struct TimelineContext: Sendable, Equatable {
    public var running: Bool
    /// Ordinaux des checkpoints réels (`git_ref != "none"`), comme `checkpoint_before` côté daemon.
    public var checkpointOrdinals: [UInt64]
    /// Steers pas encore lus par l'agent (T3 : "Steer · waiting to be read") : message steer du tour
    /// en cours sans aucun élément de l'agent après lui.
    public var unreadSteerIds: Set<String> = []
    /// [bots] A bot's home thread (`prj_bot_`): calmer rows (no "Worked for" time, minimal cards).
    public var isBotThread = false

    public init(running: Bool = false, checkpointOrdinals: [UInt64] = [], unreadSteerIds: Set<String> = []) {
        self.running = running
        self.checkpointOrdinals = checkpointOrdinals
        self.unreadSteerIds = unreadSteerIds
    }

    public init(page: TimelinePage?) {
        running = page?.thread.runState.isWorking == true
        isBotThread = page.map { isBotProject($0.thread.projectId) } ?? false
        let items = page?.items ?? []
        checkpointOrdinals = items.compactMap { i in
            i.kind.type == "checkpoint" && (i.kind.gitRef ?? "none") != "none" ? i.ordinal : nil
        }
        if running {
            let lastAgentOrdinal = items.filter { $0.kind.type != "user_message" }.map(\.ordinal).max() ?? 0
            unreadSteerIds = Set(items.filter { $0.kind.type == "user_message" && $0.kind.isSteer == true && $0.ordinal > lastAgentOrdinal }.map(\.id))
        }
    }

    public func hasCheckpoint(before ordinal: UInt64) -> Bool {
        checkpointOrdinals.contains { $0 < ordinal }
    }
}

private struct TimelineContextKey: EnvironmentKey {
    static let defaultValue = TimelineContext()
}

extension EnvironmentValues {
    public var timelineContext: TimelineContext {
        get { self[TimelineContextKey.self] }
        set { self[TimelineContextKey.self] = newValue }
    }
}

/// Complete 1-to-1 renderer for all 28 Timeline TurnItem kinds.
public struct TurnItemRow: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.timelineWorkingRunId) private var workingRunId
    public let item: TurnItem
    public let liveCommandOutput: String?
    public let callbacks: TurnItemCallbacks

    @State private var expanded = false
    @State private var secretInput = ""
    @State private var saveSecretToKeychain = true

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
        #if os(iOS)
        // Cartes de l'app iOS T3 (MobileThreadCards.swift) ; le reste est commun avec le Mac.
        if item.kind.type == "system_notice" && item.kind.level == "mcp_sign_in" {
            // thread-work-log.tsx + McpSignInSheet.tsx (MobileMcpSignIn.swift).
            MobileMcpSignInRow(item: item)
        } else if MobileThreadCards.handles(item.kind.type) {
            MobileThreadCards.card(item: item, output: liveCommandOutput, callbacks: callbacks)
        } else {
            sharedBody
        }
        #else
        sharedBody
        #endif
    }

    @ViewBuilder
    private var sharedBody: some View {
        switch item.kind.type {
        case "user_message":
            // E2E bench ids (scripts/e2e-user/CONTRACT.md): one element per message, value = item id.
            TimelineUserMessageRow(item: item, callbacks: callbacks)
                .accessibilityElement(children: .contain)
                .e2eMarker("fd.message.user", value: item.id)

        case "assistant_message":
            TimelineAssistantMessageRow(item: item, callbacks: callbacks)
                .accessibilityElement(children: .contain)
                .e2eMarker("fd.message.assistant", value: item.id)

        case "reasoning":
            TimelineReasoningRow(item: item, inProgress: item.runId == workingRunId && item.kind.durationMs == nil)

        case "proposed_plan":
            ProposedPlanCard(item: item, callbacks: callbacks)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("fd.plan.card")

        case "todo_list":
            // Calm plan card, the same on Mac and iOS (FondationTimelineStyle.swift).
            let steps = FChecklist.steps(item.kind.items ?? [])
            FChecklistCard(intro: FChecklist.intro(steps), steps: steps)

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
            // T3 V2ItemInspector : la ligne se déplie ; l'inspecteur montre le chemin, +/- et "Open diff".
            VStack(alignment: .leading, spacing: 4) {
                Button { expanded.toggle() } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "doc.badge.gearshape")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                        Text(item.kind.path ?? "file")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Spacer()
                        Text("+\(item.kind.added ?? 0)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(T3.diffAdded)
                        Text("-\(item.kind.removed ?? 0)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(T3.diffRemoved)
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(item.kind.path ?? "file"), +\(item.kind.added ?? 0) -\(item.kind.removed ?? 0)")
                if expanded {
                    VStack(alignment: .leading, spacing: 6) {
                        if let p = item.kind.path {
                            Text(p)
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(.primary)
                                .textSelection(.enabled)
                        }
                        HStack(spacing: 8) {
                            HStack(spacing: 4) {
                                Text("+\(item.kind.added ?? 0)").foregroundStyle(T3.diffAdded)
                                Text("-\(item.kind.removed ?? 0)").foregroundStyle(T3.diffRemoved)
                            }
                            .font(.system(size: 11.5, design: .monospaced))
                            if let p = item.kind.path {
                                Button("Open diff") { callbacks.onOpenDiffFile(p) }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                            }
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(FondationPalette.codeBlock(scheme))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }

        case "dynamic_tool" where item.kind.appHtml != nil:
            McpAppFrame(server: item.kind.server ?? item.kind.name ?? "MCP", html: item.kind.appHtml ?? "", onSend: callbacks.onSendMessage)

        case "system_notice" where item.kind.level == "mcp_sign_in":
            // message : "<serveur>\n<résumé>".
            let parts = (item.kind.message ?? "").components(separatedBy: "\n")
            McpSignInCard(server: parts.first ?? "", summary: parts.dropFirst().first)

        case "file_search", "web_search", "dynamic_tool":
            HStack(spacing: 8) {
                Image(systemName: item.kind.type == "web_search" ? "globe" : (item.kind.type == "file_search" ? "magnifyingglass" : "wrench.and.screwdriver"))
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                // Daemon tools read as a sentence (T3 work log: "Getting preview browser status").
                if item.kind.type == "dynamic_tool", let name = item.kind.name,
                   let activity = ToolActivity.label(name: name, summary: item.kind.summary, status: item.kind.status) {
                    Text(activity)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .help(name)
                } else {
                Text(item.kind.name ?? item.kind.query ?? item.kind.type)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
                if item.kind.type != "dynamic_tool" || ToolActivity.label(name: item.kind.name ?? "", status: nil) == nil,
                   let sum = item.kind.summary, !sum.isEmpty {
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
                        Text("Subagent · \(item.kind.role ?? "Delegate")")
                            .font(.system(size: 12.5, weight: .semibold))
                        Text(item.kind.childThreadId ?? "")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(item.kind.status ?? "running")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(FondationPalette.workingBlue)
                    if item.kind.childThreadId != nil {
                        Text("Open subagent")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(FondationPalette.workingBlue)
                    }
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
            // [ios-parity2] T3 thread-work-log : ligne d'agent, appui long pour copier.
            .accessibilityHint(item.kind.childThreadId != nil ? "Opens this agent's thread. Long press to copy." : "Long press to copy.")
            .simultaneousGesture(LongPressGesture(minimumDuration: 0.5).onEnded { _ in
                let text = "Subagent · \(item.kind.role ?? "Delegate")"
                #if os(iOS)
                UIPasteboard.general.string = text
                #else
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                #endif
            })

        case "approval_request":
            // T3 : rangée de la timeline avec ses actions (ReadOnlyThreadTimeline `kf`).
            TimelineApprovalRow(item: item, callbacks: callbacks)

        case "user_input_request":
            // T3 : on répond dans le tiroir du composer ; la timeline garde la trace. Un
            // questionnaire réglé montre ses questions et les réponses données.
            if item.kind.answer != nil, !(item.kind.questions ?? []).isEmpty {
                QuestionFormSummary(item: item, layout: .mac)
            } else {
                TimelineQuestionRecordRow(item: item)
            }

        case "secret_request":
            SecretRequestCard(item: item, callbacks: callbacks)

        case "browser_intervention":
            // EXTRA Fondation (PreviewStream.swift).
            BrowserInterventionCard(item: item, callbacks: callbacks)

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
                    .foregroundStyle(T3.diffAdded)
                Text("-\(item.kind.removed ?? 0)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(T3.diffRemoved)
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
            // T3 : "Context compaction <before> → <after> tokens" (`k4`), "Compacting context" pendant le compactage.
            TimelineLifecycleRow(icon: "arrow.down.right.and.arrow.up.left",
                                 label: TimelineWorkLabels.compaction(active: false, before: item.kind.tokensBefore,
                                                                      after: item.kind.tokensAfter))

        case "feedback_request":
            #if os(iOS)
            MobileFeedbackRequestCard(item: item, callbacks: callbacks)
            #else
            FeedbackRequestCard(item: item, callbacks: callbacks)
            #endif

        case "handoff_request":
            #if os(iOS)
            MobileHandoffRequestCard(item: item, callbacks: callbacks)
            #else
            HandoffRequestCard(item: item, callbacks: callbacks)
            #endif

        case "link_request":
            LinkRequestCard(item: item, callbacks: callbacks)

        case "handoff":
            // T3 HandoffRow "Context handoff" / modelSwitch note (TimelineHandoffRow.swift).
            TimelineHandoffItemRow(item: item)

        case "created_thread":
            TimelineCreatedThreadRow(item: item, callbacks: callbacks)

        case "workflow_opening":
            if let wf = item.kind.workflow { WorkflowOpeningBlock(workflow: wf, callbacks: callbacks) }

        case "fork":
            // T3 : "Forked from conversation" + "Open source conversation".
            // T3 : dans le fork "Forked from conversation" / "Open source conversation" ;
            // dans le thread source "Conversation fork" / "Open fork".
            if let target = item.kind.targetThreadId {
                TimelineLifecycleRow(icon: "arrow.triangle.branch", label: "Conversation fork",
                                     actionLabel: "Open fork", action: { callbacks.onOpenChildThread(target) })
            } else {
                TimelineLifecycleRow(icon: "arrow.triangle.branch", label: "Forked from conversation",
                                     actionLabel: item.kind.sourceThreadId == nil ? nil : "Open source conversation",
                                     action: { if let src = item.kind.sourceThreadId { callbacks.onOpenChildThread(src) } })
            }

        case "html_visual":
            // T3 html-render : cadre sans en-tête, bouton "Open full screen" en haut à droite (survol).
            #if os(iOS)
            // [ios-threads] T3 iOS ThreadHtmlRender : "Open <title>", "Page unavailable" / "Reload <title>".
            MobileHtmlRenderBlock(title: item.kind.title ?? "Visual", html: item.kind.html ?? "",
                                  height: CGFloat(item.kind.heightPx ?? 240))
            #else
            HTMLRenderBlock(title: item.kind.title ?? "Visual", html: item.kind.html ?? "",
                            height: CGFloat(item.kind.heightPx ?? 240))
            #endif

        case "system_notice" where item.kind.level == "fresh_session":
            TimelineFreshSessionDivider()
        case "system_notice", "notification":
            // Notice chip that opens to its text (FondationTimelineStyle.swift).
            FInlineNotice(content: .make(level: item.kind.level, title: item.kind.title,
                                         message: item.kind.message ?? item.kind.body))

        case "unknown":
            // An item the daemon itself cannot read (written by a newer Fondation): a neutral
            // line instead of a hole in the timeline.
            FInlineNotice(content: .make(level: nil, title: nil,
                                         message: "This item needs a newer Fondation."))

        case "run_interrupt_request":
            // T3 n'affiche que le résultat ("Run interrupted").
            EmptyView()

        case "run_interrupt_result":
            TimelineRunInterruptedRow(message: item.kind.message)

        case "error":
            // Compact failure row, same on Mac and iOS (TimelineFailureRow.swift).
            TimelineFailureItemRow(item: item)
                .accessibilityElement(children: .contain)
                .e2eMarker("fd.error.card", value: item.kind.code ?? "")

        default:
            EmptyView()
        }
    }

}

// ── Actions de la timeline façon T3 (TimelineUserMessageRow, TimelineAssistantRows, ProposedPlanCard) ──

/// Barre d'actions visible au survol (macOS) et toujours visible sur iOS (pas de survol).
private struct TimelineHoverActions: ViewModifier {
    @State private var hovering = false
    func body(content: Content) -> some View {
        content
            .onHover { hovering = $0 }
            .environment(\.timelineActionsVisible, alwaysVisible || hovering)
    }
    private var alwaysVisible: Bool {
        #if os(iOS)
        return true
        #else
        return false
        #endif
    }
}

private struct TimelineActionsVisibleKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    fileprivate var timelineActionsVisible: Bool {
        get { self[TimelineActionsVisibleKey.self] }
        set { self[TimelineActionsVisibleKey.self] = newValue }
    }
}

private struct TimelineMobileActionsKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// App iOS native T3 (ThreadFeed.tsx) : message utilisateur = heure + Copy message ;
    /// réponse = Copy message, Share response, Fork from this response, heure. Le Mac garde la barre du bureau.
    public var timelineMobileActions: Bool {
        get { self[TimelineMobileActionsKey.self] }
        set { self[TimelineMobileActionsKey.self] = newValue }
    }
}

private struct TimelineLatestAssistantKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

extension EnvironmentValues {
    /// [chat-ui] Id de la dernière réponse assistant terminée du fil : sur iPhone, seule celle-ci montre sa
    /// barre d'actions (Copy, Share, Fork, Read aloud, heure). Les autres gardent les mêmes actions à l'appui
    /// long (menu contextuel), comme les apps ChatGPT et Claude. `nil` = toutes les barres (comportement T3).
    public var timelineLatestAssistantId: String? {
        get { self[TimelineLatestAssistantKey.self] }
        set { self[TimelineLatestAssistantKey.self] = newValue }
    }
}

private struct TimelineMobileActionSizeKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    fileprivate var timelineMobileActionSize: Bool {
        get { self[TimelineMobileActionSizeKey.self] }
        set { self[TimelineMobileActionSizeKey.self] = newValue }
    }
}
extension View {
    /// [chat-ui] Bouton d'action iPhone : icône 13 pt dans une cible de 32 pt.
    fileprivate func timelineMobileActionSize() -> some View { environment(\.timelineMobileActionSize, true) }
}

/// Bouton icône discret des barres d'actions (Copy, Read aloud, Fork, Reply…).
private struct TimelineActionButton: View {
    let systemImage: String
    let label: String
    var tint: Color = .secondary
    let action: () -> Void
    @Environment(\.timelineMobileActionSize) private var large

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: large ? 13 : 11.5))
                .frame(width: large ? 32 : 22, height: large ? 32 : 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(tint)
        .help(label)
        .accessibilityLabel(label)
    }
}

/// Bouton "Copy" avec retour visuel (coche pendant 1,2 s).
private struct TimelineCopyButton: View {
    let text: String
    let label: String
    var systemImage = "doc.on.doc"
    @State private var copied = false
    @Environment(\.timelineMobileActionSize) private var large

    var body: some View {
        TimelineActionButton(
            systemImage: copied ? "checkmark" : systemImage,
            label: copied ? "Copied" : label,
            tint: copied ? FondationPalette.doneGreen : (large ? Color.primary.opacity(0.35) : .secondary)
        ) {
            fondationCopyToPasteboard(text)
            copied = true
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1.2))
                copied = false
            }
        }
    }
}

/// Messages dépliés ("Show full message"), gardés hors de la vue : la timeline UIKit d'iOS reconstruit ses cellules
/// (AnyView) et un @State local revenait replié juste après l'appui.
@MainActor @Observable
final class TimelineExpandedMessages {
    static let shared = TimelineExpandedMessages()
    var ids: Set<String> = []
}

/// Message utilisateur T3 : Show full message / Show less, Copy, Edit from here.
struct TimelineUserMessageRow: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.timelineContext) private var context
    @Environment(\.timelineStore) private var store
    let item: TurnItem
    let callbacks: TurnItemCallbacks
    private var showFull: Bool { TimelineExpandedMessages.shared.ids.contains(item.id) }
    @State private var confirmEdit = false
    /// Skills du projet (puces `$nom`, T3 ChatMarkdown) et puce ouverte.
    @State private var skills: [ComposerCatalogEntry] = []

    private static let collapsedLines = 12
    /// The whole message, as sent (Copy, Edit from here).
    private var text: String { item.kind.text ?? "" }
    /// A chat started from Health carries a `<health_summary>` block after the question: the
    /// bubble shows the question, the block is drawn as a chip under it.
    private var healthSplit: (summary: HealthSummaryAttachment?, rest: String) { HealthSummaryAttachment.extract(text) }
    /// What the bubble shows: the message without the health summary.
    private var shownText: String { healthSplit.rest }
    /// T3 iOS ThreadFeed : un message d'un autre agent ou d'une automatisation se replie sur une ligne.
    @State private var foldOpen = false
    private var senderFold: TimelineSenderFold? { TimelineSenderFold(sender: item.kind.sender) }
    private var foldSummary: String {
        text.components(separatedBy: .newlines).first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }?
            .trimmingCharacters(in: .whitespaces) ?? ""
    }

    /// [ios-screens] liens « Assistant quote » du message (ScreensAssistantCitation.swift).
    private var cited: (citations: [AssistantCitation], rest: String) { AssistantCitation.collect(shownText) }
    /// [ios-screens] liens de contexte du message (ScreensComposerContext.swift).
    private var contextRefs: (references: [ComposerContextRecord.Reference], rest: String) { ComposerContextRecord.collect(cited.rest) }

    @ViewBuilder private var messageText: some View {
            VStack(alignment: .leading, spacing: 6) {
                let cited = cited
                let ctx = contextRefs
                ForEach(Array(cited.citations.enumerated()), id: \.offset) { _, c in AssistantCitationChip(citation: c) }
                if !ctx.references.isEmpty {
                    ComposerContextChipRow(refs: ctx.references)
                }
                if (!ctx.rest.isEmpty || (cited.citations.isEmpty && ctx.references.isEmpty)) {
                SkillMentionMessageText(text: ctx.rest, skills: skills, lineLimit: isLong && !showFull ? Self.collapsedLines : nil,
                                        color: scheme == .dark ? Color(white: 0.89) : Color(white: 0.1)) { path in
                    callbacks.onOpenFile(path)
                }
                    .task(id: text) {
                        guard shownText.contains("$"), let store,
                              let projectId = store.currentPage?.thread.projectId else { return }
                        skills = await SkillMentionCatalog.shared.load(store: store, projectId: projectId)
                    }
                }
                if isLong {
                    Button(showFull ? "Show less" : "Show full message") {
                        let expanded = TimelineExpandedMessages.shared
                        withAnimation(.easeInOut(duration: 0.15)) {
                            if expanded.ids.contains(item.id) { expanded.ids.remove(item.id) } else { expanded.ids.insert(item.id) }
                        }
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                }
            }
    }
    private var isLong: Bool {
        shownText.count > 900 || shownText.components(separatedBy: "\n").count > Self.collapsedLines + 2
    }

    @Environment(\.timelineMobileActions) private var mobile

    var body: some View {
        HStack {
            Spacer(minLength: mobile ? 56 : 48)
            VStack(alignment: .trailing, spacing: 6) {
                if let fold = senderFold {
                    // T3 : en-tête et message dans la même bulle.
                    VStack(alignment: .leading, spacing: 0) {
                        TimelineSenderFoldHeader(fold: fold, summary: foldSummary, expanded: $foldOpen)
                        if foldOpen && !shownText.isEmpty {
                            messageText.padding(.horizontal, 14).padding(.bottom, 10)
                        }
                    }
                    .background(scheme == .dark ? Color(white: 0.118) : Color(white: 0.94))
                    .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                } else if let sender = item.kind.sender { TimelineMessageSenderHeader(sender: sender) }
                if senderFold == nil || foldOpen {
                if senderFold == nil && !shownText.isEmpty {
                    messageText
                    .padding(.horizontal, mobile ? 14 : 12)
                    .padding(.vertical, 10)
                    .background(scheme == .dark ? Color(white: mobile ? 0.125 : 0.118) : Color(white: mobile ? 0.945 : 0.94)) // iPhone: lighter, calm fill
                    // [threads-A] T3 GuestBubbleTint: 14% fuchsia over a sent guest bubble.
                    .overlay { if item.kind.sender?.attribution == "guest" { Color(red: 0.85, green: 0.27, blue: 0.94).opacity(0.14).allowsHitTesting(false) } }
                    // [chat-ui] iPhone : bulle douce, plus ronde (apps ChatGPT / Claude).
                    .clipShape(RoundedRectangle(cornerRadius: mobile ? 20 : 14, style: .continuous))
                }
                if let health = healthSplit.summary {
                    HealthSummaryChip(summary: health, id: item.id)
                }
                if let atts = item.kind.attachments, !atts.isEmpty {
                    TimelineMessageAttachments(attachments: atts)
                }
                if item.kind.isSteer == true {
                    SteerMarker(unread: context.unreadSteerIds.contains(item.id))
                }
                if let sender = item.kind.sender { TimelineMessageSenderLinks(sender: sender, callbacks: callbacks) }
                UserMessageActions(text: text, promptLink: promptLink, editDisabled: context.running, createdAtMs: item.createdAtMs) { confirmEdit = true }
                }
            }
        }
        .modifier(TimelineHoverActions())
        // Dialogue T3 à l'identique : titre, texte et trois boutons dans le même ordre.
        .alert("Edit from here?", isPresented: $confirmEdit) {
            Button("Cancel", role: .cancel) {}
            // Sans checkpoint avant ce message, il n'y a rien à restaurer.
            Button("Revert files too", role: .destructive) { edit(.revertFiles) }
                .disabled(!context.hasCheckpoint(before: item.ordinal))
            Button("Revert and keep changes") { edit(.keepChanges) }
                .keyboardShortcut(.defaultAction)
        } message: {
            Text("Rewind chat to before this message. Your prompt and attachments return to the composer. \u{201C}Revert files too\u{201D} also undoes your own edits.")
        }
        .contextMenu {
            Button("Copy") { fondationCopyToPasteboard(text) }
            Button("Copy prompt link") { fondationCopyToPasteboard(promptLink) }
            Button("Edit from here…") { confirmEdit = true }
                .disabled(context.running)
        }
        .onChange(of: context.running) { _, running in if running { confirmEdit = false } }
    }

    /// Lien vers ce message (T3 "Copy prompt link").
    private var promptLink: String { "fondation://thread/\(item.threadId)?message=\(item.id)" }

    private func edit(_ mode: EditFromHereMode) {
        callbacks.onEditFromHere(EditFromHereRequest(
            itemId: item.id,
            threadId: item.threadId,
            ordinal: item.ordinal,
            text: text,
            attachments: item.kind.attachments ?? [],
            mode: mode
        ))
    }
}

private struct UserMessageActions: View {
    @Environment(\.timelineActionsVisible) private var visible
    let text: String
    let promptLink: String
    /// T3 : "Edit from here" est désactivé pendant un tour.
    let editDisabled: Bool
    var createdAtMs: Int64 = 0
    let onEdit: () -> Void
    @Environment(\.timelineMobileActions) private var mobile

    var body: some View {
        if mobile {
            // [chat-ui] iPhone : rien sous la bulle (Copy, Copy prompt link et Edit from here sont à l'appui long,
            // l'heure est dans le séparateur de date et sous la dernière réponse).
            EmptyView()
        } else {
            desktop
        }
    }

    private var desktop: some View {
        HStack(spacing: 2) {
            TimelineCopyButton(text: text, label: "Copy")
            TimelineCopyButton(text: promptLink, label: "Copy prompt link", systemImage: "link")
            TimelineActionButton(systemImage: "arrow.uturn.backward", label: "Edit from here", action: onEdit)
                .disabled(editDisabled)
                .opacity(editDisabled ? 0.4 : 1)
        }
        // Comme T3 (boutons gardés dans le DOM) : invisibles hors survol mais lisibles par l'accessibilité.
        .opacity(visible ? 1 : 0.001)
        .allowsHitTesting(visible)
    }
}

/// Message assistant T3 : Copy message, Read aloud, Fork from this response,
/// Reply to this response, heure avec date complète en tooltip.
struct TimelineAssistantMessageRow: View {
    let item: TurnItem
    let callbacks: TurnItemCallbacks

    /// Perf: a streaming reply reads its newest chunk from `TimelineLiveStream` (only this row updates).
    private var text: String { streaming ? TimelineLiveStream.shared.text(for: item) : (item.kind.text ?? "") }
    private var streaming: Bool { item.kind.streaming == true }
    /// Mac "Response streaming": a streaming reply shows its text live (default), its finished paragraphs,
    /// or nothing until the turn ends.
    private var shownText: String {
        #if os(macOS)
        if streaming { return ResponseStreaming(stored: UserDefaults.standard.string(forKey: ResponseStreaming.key)).visibleText(text) }
        #endif
        return text
    }
    @Environment(\.timelineMobileActions) private var mobile
    @Environment(\.timelineLatestAssistantId) private var latestId
    #if os(iOS)
    /// [chat-ui] iPhone : corps de réponse en 16 pt qui suit Dynamic Type (14 pt fixe était petit sur téléphone).
    @ScaledMetric(relativeTo: .body) private var mobileFontSize: CGFloat = 16
    @Environment(\.timelineReplyScale) private var replyScale
    #endif

    /// [chat-ui] Barre d'actions visible : partout sur Mac, seulement sous la dernière réponse sur iPhone.
    private var showsActions: Bool { !mobile || latestId == nil || latestId == item.id }

    @Environment(\.appFonts) private var appFonts
    private var fontSize: CGFloat {
        #if os(iOS)
        return mobile ? (mobileFontSize * replyScale).rounded() : 14
        #else
        return (14 * appFonts.textScale).rounded() // Mac Settings > Appearance > Text size
        #endif
    }

    var body: some View {
        VStack(alignment: .leading, spacing: mobile ? 10 : 6) {
            MarkdownView(shownText, fontSize: fontSize, onOpenFile: callbacks.onOpenFile)
            if streaming {
                if !mobile { ProgressView().controlSize(.mini) }
            } else if !text.isEmpty && showsActions {
                AssistantMessageActions(item: item, text: text, callbacks: callbacks,
                                        pinned: !mobile && latestId == item.id)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(TimelineHoverActions())
        #if os(iOS)
        // [chat-ui] Réponses plus anciennes : mêmes actions à l'appui long, sans barre sous chaque message.
        .contextMenu(mobile && !streaming && !showsActions && !text.isEmpty ? ContextMenu {
            Button { fondationCopyToPasteboard(text) } label: { Label("Copy message", systemImage: "doc.on.doc") }
            ShareLink(item: text) { Label("Share response", systemImage: "square.and.arrow.up") }
            Button { callbacks.onFork(item.id) } label: { Label("Fork from this response", systemImage: "arrow.triangle.branch") }
            Button { callbacks.onSpeakText(text) } label: { Label("Read aloud", systemImage: "speaker.wave.2") }
            Button { callbacks.onReply(text) } label: { Label("Reply to this response", systemImage: "arrowshape.turn.up.left") }
        } : nil)
        #endif
        #if os(macOS)
        .contextMenu {
            if !streaming {
                Button("Copy message") { fondationCopyToPasteboard(text) }
                Button("Read aloud") { callbacks.onSpeakText(text) }
                Button("Fork from this response") { callbacks.onFork(item.id) }
                Button("Reply to this response") { callbacks.onReply(text) }
            }
        }
        #endif
        // iOS : pas de menu de ligne (T3 iOS ThreadFeed.tsx n'en a pas, les actions sont les boutons du
        // dessous) ; l'appui long sélectionne le texte et ouvre le menu de sélection avec "Cite".
    }
}

private struct AssistantMessageActions: View {
    @Environment(\.timelineActionsVisible) private var visible
    let item: TurnItem
    let text: String
    let callbacks: TurnItemCallbacks
    /// Mac : barre toujours visible sous la dernière réponse terminée du fil (Claude, Codex) ; au survol ailleurs.
    var pinned = false

    private var date: Date { Date(timeIntervalSince1970: TimeInterval(item.createdAtMs) / 1000) }

    @Environment(\.timelineMobileActions) private var mobile
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if mobile {
            // [chat-ui] Barre discrète : icônes fines en gris tertiaire, cibles de 32 pt, heure à la fin.
            HStack(spacing: 4) {
                TimelineCopyButton(text: text, label: "Copy message").timelineMobileActionSize()
                ShareLink(item: text) {
                    Image(systemName: "square.and.arrow.up").font(.system(size: 13, weight: .regular)).foregroundStyle(.tertiary)
                        .frame(width: 32, height: 32).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Share response")
                TimelineActionButton(systemImage: "arrow.triangle.branch", label: "Fork from this response", tint: Color.primary.opacity(0.35)) {
                    callbacks.onFork(item.id)
                }
                .timelineMobileActionSize()
                // T3 iOS ThreadFeed.tsx : ReadAloudButton après Fork.
                ReadAloudMessageButton(text: text, mobile: true) { callbacks.onSpeakText(text) }
                if item.createdAtMs > 0 {
                    // Theme muted grey: 12 pt tertiary failed the contrast audit (E2E G3), and
                    // .secondary is still 3.4:1 on white in light mode (E2E G2 light).
                    Text(TimestampFormat.current.time(date))
                        .font(.system(size: 12)).foregroundStyle(T3.fgMuted(scheme)).padding(.leading, 6)
                }
            }
            .padding(.leading, -8)
        } else {
            desktop
        }
    }

    private var desktop: some View {
        HStack(spacing: 2) {
            TimelineCopyButton(text: text, label: "Copy message")
            ReadAloudMessageButton(text: text) { callbacks.onSpeakText(text) }
            TimelineActionButton(systemImage: "arrow.triangle.branch", label: "Fork from this response") {
                callbacks.onFork(item.id)
            }
            TimelineActionButton(systemImage: "arrowshape.turn.up.left", label: "Reply to this response") {
                callbacks.onReply(text)
            }
            if item.createdAtMs > 0 {
                Text(TimestampFormat.current.time(date))
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .padding(.leading, 6)
                    .help(TimestampFormat.current.full(date))
            }
        }
        // Comme T3 (boutons gardés dans le DOM) : invisibles hors survol mais lisibles par l'accessibilité.
        .opacity(visible || pinned ? 1 : 0.001)
        .allowsHitTesting(visible || pinned)
    }
}

/// Carte de plan T3 : Expand/Collapse plan, menu Copy to clipboard / Download as markdown.
struct ProposedPlanCard: View {
    @Environment(\.colorScheme) private var scheme
    let item: TurnItem
    let callbacks: TurnItemCallbacks
    @Environment(\.planSaveToWorkspace) private var saveToWorkspace
    @State private var expanded = false
    @State private var savingToWorkspace = false

    private static let collapsedHeight: CGFloat = 240
    private var markdown: String { item.kind.markdown ?? "" }
    private var title: String { item.kind.title ?? "Plan proposé" }
    private var isLong: Bool {
        markdown.count > 900 || markdown.components(separatedBy: "\n").count > 14
    }
    private var fileName: String {
        let base = title.lowercased()
            .map { $0.isLetter || $0.isNumber ? $0 : "-" }
            .reduce(into: "") { acc, c in if !(c == "-" && acc.last == "-") { acc.append(c) } }
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return (base.isEmpty ? "plan" : base) + ".md"
    }
    private var exportText: String {
        markdown.hasPrefix("#") ? markdown : "# \(title)\n\n\(markdown)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "list.bullet.clipboard")
                    .foregroundStyle(FondationPalette.terracotta)
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                if let app = item.kind.approved {
                    Text(app ? "Approuvé" : "Refusé")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(app ? FondationPalette.doneGreen : FondationPalette.diffRed)
                }
                Menu {
                    Button("Copy to clipboard") { fondationCopyToPasteboard(exportText) }
                    #if os(macOS)
                    Button("Download as markdown") { saveMarkdown() }
                    #else
                    ShareLink("Download as markdown", item: exportText, preview: SharePreview(fileName))
                    #endif
                    if saveToWorkspace != nil {
                        Button("Save to workspace") { savingToWorkspace = true }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 12))
                        .frame(width: 22, height: 18)
                        .contentShape(Rectangle())
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
                .foregroundStyle(.secondary)
                .help("Plan actions")
                .accessibilityLabel("Plan actions")
                .sheet(isPresented: $savingToWorkspace) {
                    PlanSaveToWorkspaceSheet(path: fileName) { p in saveToWorkspace?(p, exportText) }
                }
            }

            MarkdownView(markdown, fontSize: 13, onOpenFile: callbacks.onOpenFile)
                .frame(maxHeight: isLong && !expanded ? Self.collapsedHeight : nil, alignment: .top)
                .clipped()
                .mask {
                    if isLong && !expanded {
                        LinearGradient(
                            stops: [.init(color: .black, location: 0.75), .init(color: .clear, location: 1)],
                            startPoint: .top, endPoint: .bottom
                        )
                    } else {
                        Rectangle()
                    }
                }

            if isLong {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) { expanded.toggle() }
                } label: {
                    HStack(spacing: 4) {
                        Text(expanded ? "Collapse plan" : "Expand plan")
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 9.5, weight: .semibold))
                    }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }

            if item.kind.approved == nil {
                HStack(spacing: 8) {
                    Button("Approuver et exécuter") {
                        callbacks.onApprovePlan(item.id, true, nil)
                    }
                    .fProminentButton(fill: 0xD97757, glass: false) // FondationPalette.terracotta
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
    }

    #if os(macOS)
    private func saveMarkdown() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = fileName
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.canCreateDirectories = true
        let text = exportText
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            try? text.write(to: url, atomically: true, encoding: .utf8)
        }
    }
    #endif
}


/// Marqueur T3 sous un message steer (E0) : icône + "Steer" ou "Steer · waiting to be read", 12 px muted,
/// infobulle "Steered the active turn" / "Waiting for the agent to read this. …".
struct SteerMarker: View {
    let unread: Bool
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "arrow.turn.down.right").font(.system(size: 10))
            #if os(iOS)
            // iPhone (minimal thread, 2026-12-19): a read steer is a bare arrow; words only while
            // the agent has not read it yet. VoiceOver keeps the full label.
            if unread { Text("Waiting to be read") }
            #else
            Text(unread ? "Steer · waiting to be read" : "Steer")
            #endif
        }
        .font(.system(size: 12))
        .foregroundStyle(.secondary)
        .padding(.trailing, 4)
        .help(unread ? "Waiting for the agent to read this. It reads steers between steps, after a running command finishes." : "Steered the active turn")
        .accessibilityElement(children: .combine)
        .accessibilityLabel(unread ? "Steer · waiting to be read" : "Steer")
    }
}


/// SecretRequestCard de T3 (apps/mobile/src/features/threads/SecretRequestCard.tsx,
/// packages/client-runtime/src/secretRequest.ts) : titre, raison, bouton "Open <host>" pour `url`,
/// un champ par valeur (`fields`, masqués sauf `secret: false`), "Save securely", note de
/// confidentialité selon `delivery`, "Decline". Statuts T3 : "Saved securely and kept private",
/// "Declined", "Request ended". La valeur n'est jamais écrite dans la timeline ni gardée par l'app.
struct SecretRequestCard: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.openURL) private var openURL
    let item: TurnItem
    let callbacks: TurnItemCallbacks
    @State private var values: [String: String] = [:]
    @State private var revealed: Set<String> = []
    @State private var busy = false
    /// Réponse donnée depuis cette vue, avant que le démon ne renvoie `status`.
    @State private var outcome: String?

    private var label: String { item.kind.label ?? "Secret" }
    private var fields: [SecretRequestFieldDTO] { item.kind.fields ?? [] }
    private var inputs: [(key: String, label: String, placeholder: String, secret: Bool)] {
        if fields.isEmpty { return [("", label, item.kind.placeholder ?? "Paste the secret", true)] }
        return fields.map { ($0.name, $0.label, $0.placeholder ?? "", $0.secret != false) }
    }
    private var status: String {
        if let s = item.kind.status, s != "pending" { return s }
        if item.kind.answered == true { return outcome ?? "saved" }
        return "pending"
    }
    /// T3 `secretRequestPrivacyNote`.
    private var privacyNote: String {
        if item.kind.delivery != "file" { return "Stored securely, never shown to the agent" }
        return fields.isEmpty
            ? "Kept out of chat, in a private file this agent's commands can read for 24 hours"
            : "Kept out of chat, in private files this agent's commands can read for 24 hours"
    }
    private var pageURL: URL? {
        guard let raw = item.kind.url, let u = URL(string: raw), ["http", "https"].contains(u.scheme ?? ""), u.host?.isEmpty == false else { return nil }
        return u
    }
    private var complete: Bool { inputs.allSatisfy { !(values[$0.key] ?? "").trimmingCharacters(in: .whitespaces).isEmpty } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(label).font(.system(size: 14, weight: .medium))
            if let r = item.kind.reason, !r.trimmingCharacters(in: .whitespaces).isEmpty {
                Text(r).font(.system(size: 13)).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if status != "pending" {
                HStack(spacing: 6) {
                    Image(systemName: status == "declined" ? "xmark" : (status == "cancelled" ? "clock" : "lock")).font(.system(size: 12))
                    Text(status == "declined" ? "Declined" : (status == "cancelled" ? "Request ended" : "Saved securely and kept private"))
                }
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("secretRequestStatus")
            } else if let reqId = item.kind.requestId {
                if let u = pageURL {
                    Button { openURL(u) } label: { Label("Open \(u.host ?? "")", systemImage: "arrow.up.right.square") }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("secretRequestOpenPage")
                }
                ForEach(inputs, id: \.key) { input in
                    VStack(alignment: .leading, spacing: 4) {
                        if !fields.isEmpty { Text(input.label).font(.system(size: 12)).foregroundStyle(.secondary) }
                        HStack(spacing: 4) {
                            Group {
                                if !input.secret || revealed.contains(input.key) {
                                    TextField(input.placeholder, text: binding(input.key))
                                } else {
                                    SecureField(input.placeholder, text: binding(input.key))
                                }
                            }
                            .textFieldStyle(.plain)
                            .font(.system(size: 13, design: input.secret ? .monospaced : .default))
                            .autocorrectionDisabled()
                            .accessibilityLabel(fields.isEmpty ? label : input.label)
                            .accessibilityIdentifier("secretField_\(input.key.isEmpty ? "value" : input.key)")
                            .onSubmit { save(reqId) }
                            if input.secret {
                                Button {
                                    if revealed.contains(input.key) { revealed.remove(input.key) } else { revealed.insert(input.key) }
                                } label: {
                                    Image(systemName: revealed.contains(input.key) ? "eye.slash" : "eye").font(.system(size: 12)).frame(width: 22, height: 22)
                                }
                                .buttonStyle(.plain)
                                .foregroundStyle(.secondary)
                                .accessibilityLabel("Show \(input.label)")
                            }
                        }
                        .padding(.horizontal, 8)
                        .frame(height: 32)
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.15)))
                    }
                }
                Button("Save securely") { save(reqId) }
                    .fAccentProminentButton(glass: false)
                    .disabled(busy || !complete)
                    .accessibilityIdentifier("secretRequestSave")
                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "lock").font(.system(size: 11))
                        Text(privacyNote)
                    }
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Button("Decline") { busy = true; outcome = "declined"; callbacks.onRequestAction(.secretDecline(requestId: reqId)) }
                        .buttonStyle(.plain)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .disabled(busy)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(FondationPalette.surfaceCard(scheme))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.1)))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func binding(_ key: String) -> Binding<String> {
        Binding(get: { values[key] ?? "" }, set: { values[key] = $0 })
    }

    private func save(_ reqId: String) {
        guard complete, !busy else { return }
        busy = true
        outcome = "saved"
        let sent = values
        values = [:]
        if fields.isEmpty {
            // T3 : le démon garde la valeur ; l'app ne la met pas au Trousseau.
            callbacks.onSubmitSecret(reqId, sent[""] ?? "", false)
        } else {
            callbacks.onRequestAction(.secretSave(requestId: reqId, values: sent))
        }
    }
}
