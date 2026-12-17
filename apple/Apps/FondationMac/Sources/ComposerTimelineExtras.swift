import AppKit
import FondationKit
import SwiftUI
import AVFoundation
import UniformTypeIdentifiers

// Compléments T3 du composer et de la timeline, branchés par de petites lignes dans
// FondationMacApp.swift :
// - composer réduit "Expand composer" (fenêtre étroite) ;
// - glisser-déposer de fichiers et de threads, calque "Drop files to attach" ;
// - ⌘⌥↵ "Send and start new thread", ⌘↵ "Send and go to next thread", "Start in background" ;
// - bouton flottant "Scroll to end" ;
// - envoi retenu "Sending message" / "Edit or press Esc to cancel" / Cancel ;
// - bascule de compaction "Compact" / "Keep" et bouton "Compact and send" ;
// - "Resume thread" sur un thread en pause (limite d'usage) ;
// - bannière d'état du fournisseur, pile de bannières (Show details, Dismiss warning), barre lecture seule ;
// - "More composer controls" (disposition compacte).

private let debugEnv = ProcessInfo.processInfo.environment

// MARK: - État partagé

@MainActor
@Observable
final class ComposerExtras {
    /// "Expand composer" : le composer réduit a été ouvert.
    var expanded = false
    /// Calque "Drop files to attach" visible.
    var dropTargeted = false
    /// Envoi retenu (T3 `held-composer-send`) : texte en attente de connexion.
    var heldText: String?
    @ObservationIgnored private var heldTask: Task<Void, Never>?
    /// Bascule de compaction : `true` = "Keep" (garder tout l'historique).
    var keepFullHistory = false
    /// Bannières fermées (identifiants).
    var dismissed: Set<String> = []
    /// "Suggest next prompt" (T3) : suggestion du thread affiché, et runs dont la suggestion a été écartée.
    var suggestion: PromptSuggestion?
    var suggestionThread: String?
    var dismissedSuggestionRuns: Set<String> = []
    /// Préférence T3 `promptSuggestionsEnabled` (activée par défaut dans Fondation : prédiction locale gratuite).
    @ObservationIgnored var suggestionsEnabled: Bool {
        UserDefaults.standard.object(forKey: "pref.chat.suggestNextPrompt") as? Bool ?? true
    }

    func visibleSuggestion(store: FondationStoreViewModel, text: String) -> String? {
        guard text.isEmpty, let s = suggestion, suggestionThread == store.selectedThreadId,
              !dismissedSuggestionRuns.contains(s.runId),
              store.selectedThread?.runState.isWorking != true else { return nil }
        return s.text
    }

    func refreshSuggestion(store: FondationStoreViewModel) async {
        guard suggestionsEnabled, let tid = store.selectedThreadId else { suggestion = nil; return }
        let s = await store.promptSuggestion(threadId: tid)
        if store.selectedThreadId == tid { suggestion = s; suggestionThread = tid }
    }

    /// T3 `/clear` : threads dont le prochain message démarre une session neuve (bannière
    /// "Your next message starts a fresh session", annulable par "Keep the current session").
    var freshSessionThreads: Set<String> = debugEnv["FONDATION_FRESH_SESSION"].map { Set([$0]) } ?? []
    /// T3 "Reply to this response" : citation en bandeau "Replying to", annulable ("Cancel reply").
    var replyQuote: String?
    /// Texte sélectionné dans la timeline (barre T3 "Cite" / "Ask in side chat").
    var selection: String?
    /// Citations posées par "Cite" (puces T3 au-dessus du composer, commentaire facultatif).
    var citations: [ComposerCitation] = debugEnv["FONDATION_CITATION"].map { [ComposerCitation(text: $0)] } ?? []
    /// T3 "Choose models" : modèles choisis par ⇧-clic dans le sélecteur (brouillon seulement).
    /// Deux ou plus : un thread par modèle, chacun dans son worktree.
    var multiModels: [String] = debugEnv["FONDATION_MULTI_MODELS"].map { $0.split(separator: ",").map(String.init) } ?? []
    @ObservationIgnored private var mouseMonitor: Any?
    @ObservationIgnored private var ignoreSelectionUntil = Date.distantPast

    /// Brouillon de triage (T3 TriageDraftHero "What went wrong?").
    var triage = debugEnv["FONDATION_TRIAGE_DRAFT"] == "1"
    static let triagePreamble = "Triage a Fondation problem. Read Fondation's logs (`fondationd doctor`, `fondationd diagnostics`) and source on this machine to find the cause. Ask before you apply a fix or post anything.\n\n"

    /// Texte envoyé : la citation de réponse passe devant le prompt, puis le bandeau disparaît.
    func applyReply(_ text: String) -> String {
        if triage {
            triage = false
            return Self.triagePreamble + text
        }
        var out = text
        if !citations.isEmpty {
            let cited = citations.map(\.markdown).joined(separator: "\n\n")
            citations = []
            out = out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? cited : cited + "\n\n" + out
        }
        guard let q = replyQuote else { return out }
        replyQuote = nil
        return Self.quoted(q) + "\n\n" + out
    }

    /// Envoi du composer visible (⌘Entrée de l'éditeur de commentaire de citation).
    func sendNow() { keySend?(false) }
    /// "Start in background" : revenir au brouillon dès que le thread est créé.
    var returnToDraft = false
    /// Envoi du composer affiché, appelé par les raccourcis ⌘↵ et ⌘⌥↵ (`true` = ⌥).
    @ObservationIgnored private var keySend: ((_ option: Bool) -> Void)?
    @ObservationIgnored private var keySendOwner: UUID?
    @ObservationIgnored private var keyMonitor: Any?

    init() {
        if debugEnv["FONDATION_HELD_SEND"] == "1" {
            heldText = debugEnv["FONDATION_COMPOSER_TEXT"] ?? ""
        }
        // ⌘⌥↵ passe avant le champ de texte (⌥↵ y insérerait un retour à la ligne).
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            let mods = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard e.keyCode == 36 || e.keyCode == 76, mods.contains(.command), !mods.contains(.shift),
                  !mods.contains(.control), let send = self?.keySend else { return e }
            send(mods.contains(.option))
            return nil
        }
        if let forced = debugEnv["FONDATION_SELECTION"] { selection = forced }
        // Texte des réponses rendu par NSTextView (FondationKit) : la sélection est publiée avec sa plage.
        TimelineTextSelection.shared.onChange = { [weak self] text in
            guard let self, debugEnv["FONDATION_SELECTION"] == nil, Date() > self.ignoreSelectionUntil else { return }
            self.selection = text
        }
        // La sélection d'un Text SwiftUI n'est pas observable : après chaque clic, on demande
        // une copie au premier répondeur et on restaure aussitôt le presse-papiers.
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseUp) { [weak self] e in
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(40))
                self?.probeSelection()
            }
            return e
        }
    }

    private func probeSelection() {
        guard Date() > ignoreSelectionUntil, debugEnv["FONDATION_SELECTION"] == nil else { return }
        let responder = NSApp.keyWindow?.firstResponder
        if let tv = responder as? NSTextView, tv.isEditable { return }
        // Vue texte des réponses : sa sélection arrive déjà par TimelineTextSelection.
        if let tv = responder as? NSTextView, tv.accessibilityLabel() == "Response text" { return }
        let pb = NSPasteboard.general
        let saved: [NSPasteboardItem] = (pb.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for t in item.types { if let d = item.data(forType: t) { copy.setData(d, forType: t) } }
            return copy
        }
        let before = pb.changeCount
        NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil)
        guard pb.changeCount != before else { selection = nil; return }
        let text = pb.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        pb.clearContents()
        if !saved.isEmpty { pb.writeObjects(saved) }
        selection = text.isEmpty ? nil : text
    }

    /// Bloc cité Markdown, comme la citation T3.
    static func quoted(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false).map { "> " + $0 }.joined(separator: "\n")
    }

    func consumeSelection() -> String? {
        let s = selection
        selection = nil
        TimelineTextSelection.shared.clear()
        ignoreSelectionUntil = Date().addingTimeInterval(0.4)
        return s
    }

    /// Le composer visible s'inscrit pour les raccourcis d'envoi (le dernier apparu gagne).
    func registerKeySend(_ owner: UUID, _ send: @escaping (_ option: Bool) -> Void) {
        keySendOwner = owner
        keySend = send
    }

    func unregisterKeySend(_ owner: UUID) {
        guard keySendOwner == owner else { return }
        keySendOwner = nil
        keySend = nil
    }

    // ── Envoi retenu ──

    /// À appeler en tête de `submitPrompt`. Retient l'envoi tant que le daemon est hors ligne
    /// (le texte reste dans le composer) et rappelle `resume` dès que la connexion revient.
    /// Renvoie `true` si l'envoi est retenu.
    func interceptSend(store: FondationStoreViewModel, text: String, resume: @escaping @MainActor () -> Void) -> Bool {
        if heldText != nil { return true }
        guard !store.isConnected else { return false }
        heldText = text
        heldTask?.cancel()
        heldTask = Task { @MainActor [weak self] in
            while !Task.isCancelled, !store.isConnected {
                try? await Task.sleep(for: .milliseconds(400))
            }
            guard let self, !Task.isCancelled, self.heldText != nil else { return }
            self.heldText = nil
            self.heldTask = nil
            resume()
        }
        return true
    }

    func cancelHeld() {
        heldTask?.cancel()
        heldTask = nil
        heldText = nil
    }

    // ── Compaction ──

    /// Nombre de tokens à compacter avant le prochain envoi, ou `nil` si T3 n'afficherait pas
    /// la bascule. Estimation locale : historique depuis la dernière compaction, thread au repos
    /// depuis plus d'une heure (cache du fournisseur expiré) et au moins 20 000 tokens.
    func compactionTokens(_ store: FondationStoreViewModel) -> Int? {
        if let forced = debugEnv["FONDATION_COMPACT_TOKENS"].flatMap(Int.init) { return forced }
        guard let page = store.currentPage, page.thread.id == store.selectedThreadId,
              !page.thread.runState.isWorking, !page.thread.runState.isPausedLimit,
              let last = page.items.last else { return nil }
        let idleMs = Int64(Date().timeIntervalSince1970 * 1000) - last.updatedAtMs
        guard idleMs > 3_600_000 else { return nil }
        let start = page.items.lastIndex { $0.kind.type == "compaction" }.map { $0 + 1 } ?? 0
        let chars = page.items[start...].reduce(0) { $0 + $1.searchableText.count }
        let tokens = chars / 4
        return tokens >= 20_000 ? tokens : nil
    }

    /// "Compact and send" actif pour ce thread.
    func compactsBeforeSend(_ store: FondationStoreViewModel) -> Bool {
        compactionTokens(store) != nil && !keepFullHistory
    }

    /// Compacte l'historique puis attend la fin de la compaction (60 s au plus).
    func compactFirstIfNeeded(store: FondationStoreViewModel, threadId: String?) async {
        // `/clear` de T3 : la session native est oubliée juste avant le message suivant.
        if let threadId, freshSessionThreads.remove(threadId) != nil {
            await store.startFreshSession(threadId: threadId)
            return
        }
        guard let threadId, threadId == store.selectedThreadId, compactsBeforeSend(store) else { return }
        await store.compactThread(threadId)
        for _ in 0..<240 {
            try? await Task.sleep(for: .milliseconds(250))
            if store.shell?.activeThreads.first(where: { $0.id == threadId })?.runState.isWorking != true { break }
        }
        keepFullHistory = false
    }

    // ── Bouton d'envoi ──

    func isPaused(_ store: FondationStoreViewModel) -> Bool {
        // FONDATION_PAUSED=1 : force l'état "en pause" (capture de debug).
        store.selectedThread?.runState.isPausedLimit == true || (debugEnv["FONDATION_PAUSED"] == "1" && store.selectedThreadId != nil)
    }

    /// Libellé accessible du bouton d'envoi, comme T3.
    func sendLabel(store: FondationStoreViewModel, editingQueued: Bool, followUp: String) -> String {
        let working = store.selectedThread?.runState.isWorking == true
        if !store.isConnected { return heldText != nil ? "Sending when ready" : "Environment disconnected" }
        if isPaused(store) && !editingQueued { return "Resume thread" }
        if editingQueued { return "Update queued message" }
        if compactsBeforeSend(store) { return "Compact and send" }
        if working { return followUp == "queue" ? "Queue message" : "Steer message" }
        return "Submit message"
    }

    func sendHelp(store: FondationStoreViewModel) -> String {
        if let t = compactionTokens(store), !keepFullHistory {
            return "Summarize \(Self.formatTokens(t)) tokens of history, then send"
        }
        return "Send message"
    }

    /// Envoi depuis le bouton ou un raccourci : ⌘↵ et ⌘⌥↵ ajoutent une navigation après l'envoi.
    func routeSend(
        store: FondationStoreViewModel,
        canSend: Bool,
        sendShortcut: String,
        forceNewThread: Bool = false,
        forceCommand: Bool = false,
        setText: (String) -> Void,
        submit: () -> Void
    ) {
        // L'événement en cours (raccourci ou clic) porte les modificateurs, même synthétique.
        let flags = NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags
        let cmd = flags.contains(.command) || forceCommand
        let opt = flags.contains(.option) || forceNewThread
        let draft = store.selectedThreadId == nil
        let working = store.selectedThread?.runState.isWorking == true
        if !canSend {
            // "Resume thread" : relance un thread en pause même sans texte.
            guard isPaused(store) else { return }
            setText("Continue")
        }
        let current = store.selectedThreadId
        submit()
        if draft {
            // ⌘↵ / ⌘⌥↵ sur un brouillon : "Start in background".
            if (cmd && sendShortcut == "enter") || (cmd && opt) {
                returnToDraft = true
                Task { @MainActor [weak self] in
                    // Le thread naît au premier message : on revient au brouillon dès qu'il est ouvert.
                    // createThread puis loadThread re-sélectionnent le thread : on attend que le tour
                    // soit lancé (thread chargé et en cours) avant de revenir au brouillon.
                    var born: String?
                    for _ in 0..<120 {
                        try? await Task.sleep(for: .milliseconds(125))
                        if born == nil { born = store.selectedThreadId }
                        if let born, store.selectedThread?.id == born,
                           store.selectedThread?.runState.isWorking == true { break }
                    }
                    guard let self, self.returnToDraft, let born else { return }
                    self.returnToDraft = false
                    ComposerCommands.post("newThread")
                    // Filet : un rechargement tardif peut rouvrir le thread juste créé.
                    try? await Task.sleep(for: .milliseconds(700))
                    if store.selectedThreadId == born { ComposerCommands.post("newThread") }
                }
            }
        } else if !working, cmd, opt {
            // L'envoi lit le thread choisi dans une tâche : on ne change de vue qu'après.
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(150))
                ComposerCommands.post("newThread")
            }
        } else if !working, cmd, sendShortcut == "enter", let next = Self.nextThread(after: current, store: store) {
            Task {
                try? await Task.sleep(for: .milliseconds(150))
                await store.loadThread(next)
            }
        }
    }

    /// Thread suivant dans l'ordre de la sidebar (épinglés puis récents), en boucle.
    static func nextThread(after id: String?, store: FondationStoreViewModel) -> String? {
        let list = (store.shell?.activeThreads ?? [])
            .filter { $0.isSideChat != true && $0.settledAtMs == nil }
            .sorted { a, b in
                if (a.pinned == true) != (b.pinned == true) { return a.pinned == true }
                return a.updatedAtMs > b.updatedAtMs
            }
        guard list.count > 1, let id, let i = list.firstIndex(where: { $0.id == id }) else { return list.first { $0.id != id }?.id }
        return list[(i + 1) % list.count].id
    }

    /// Format T3 (`wS`) : 950, 12.3k, 45k, 1.2m.
    static func formatTokens(_ n: Int) -> String {
        let d = Double(n)
        if n < 1000 { return "\(n)" }
        if n < 10_000 { return String(format: "%gk", (d / 100).rounded() / 10) }
        if n < 999_500 { return "\(Int((d / 1000).rounded()))k" }
        return String(format: "%gm", (d / 100_000).rounded() / 10)
    }
}

enum ComposerCommands {
    static func post(_ c: String) { NotificationCenter.default.post(name: .fondationCommand, object: c) }
}

// MARK: - Disposition compacte

private struct ComposerCompactKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
    /// Composer étroit (T3 `@max-[560px]/composer-surface`) : les contrôles passent dans "More composer controls".
    var composerCompact: Bool {
        get { self[ComposerCompactKey.self] }
        set { self[ComposerCompactKey.self] = newValue }
    }
}

/// Enveloppe du composer : pile de bannières au-dessus, composer réduit ("Expand composer")
/// en fenêtre étroite, barre lecture seule, Esc annule l'envoi retenu.
struct ComposerShell<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var cx: ComposerExtras
    let store: FondationStoreViewModel
    let width: CGFloat
    @Binding var prompt: String
    var newThread = false
    @ViewBuilder let content: () -> Content

    /// T3 `max-sm` : 640 pt.
    private var collapsed: Bool {
        width < 640 && !cx.expanded && !prompt.contains(" ") && !prompt.contains("\n") && cx.heldText == nil
    }

    var body: some View {
        VStack(spacing: 8) {
            if let sel = cx.selection, store.selectedThreadId != nil {
                TimelineSelectionBar(
                    selection: sel,
                    onCite: {
                        // T3 : la sélection devient une puce de citation (commentaire facultatif).
                        guard let sel = cx.consumeSelection() else { return }
                        cx.citations.append(ComposerCitation(text: sel))
                        cx.expanded = true
                    },
                    onAskSide: {
                        guard let sel = cx.consumeSelection() else { return }
                        // "/side" ouvre la discussion latérale à l'envoi, avec la citation.
                        prompt = "/side " + ComposerExtras.quoted(sel) + "\n\n"
                        cx.expanded = true
                    })
            }
            if let voice = VoiceController.active, voice.currentText != nil, store.selectedThreadId != nil {
                ReadAloudBar(voice: voice)
            }
            ComposerBannerStack(cx: cx, store: store)
            ComposerCitationChips(cx: cx)
            if let ro = ReadOnlyComposerBar.state(store) {
                ReadOnlyComposerBar(label: ro.label, via: ro.via, working: ro.working)
            } else if collapsed {
                CollapsedComposerBar(prompt: prompt, placeholder: newThread ? "Ask anything..." : "Ask anything...",
                                     sendLabel: cx.compactsBeforeSend(store) ? "Open composer to compact and send" : "Submit message") {
                    cx.expanded = true
                }
            } else {
                content().environment(\.composerCompact, width < 560)
            }
        }
        // "Preview media" d'un lien de fichier : aperçu agrandi (FondationKit ExpandedMediaView).
        .modifier(MediaPreviewHost(enabled: !newThread))
        .task(id: store.baseURL) { MacActiveDaemon.track(store) }
        .onChange(of: prompt) { _, new in
            if let held = cx.heldText, new != held { cx.cancelHeld() }
        }
        .onKeyPress(.escape) {
            guard cx.heldText != nil else { return .ignored }
            cx.cancelHeld()
            return .handled
        }
        .onChange(of: store.selectedThreadId) { _, new in
            if new != nil { cx.triage = false }
            cx.keepFullHistory = false
            if width < 640 { cx.expanded = false }
        }
        // "Add to chat" / "Use template" : texte ajouté au composer visible (règle T3 O7 pour les modèles).
        .onReceive(NotificationCenter.default.publisher(for: .fondationAddToChat)) { note in
            guard let text = note.object as? String, newThread == (store.selectedThreadId == nil) else { return }
            // T3 : un composer en lecture seule, ou dont l'envoi attend la connexion, refuse l'ajout.
            if ReadOnlyComposerBar.state(store) != nil || cx.heldText != nil {
                ToastCenter.shared.show(.error, "Unable to add to chat", description: "The chat isn't ready to accept input right now.")
                return
            }
            if text.hasPrefix(ArtifactTemplate.appendMarker) {
                prompt = ArtifactTemplate.append(String(text.dropFirst(ArtifactTemplate.appendMarker.count)), to: prompt)
            } else {
                prompt += (prompt.isEmpty || prompt.hasSuffix("\n") ? "" : "\n") + text
            }
            cx.expanded = true
        }
        // "Delete comment" d'une annotation de diff : retire le bloc ajouté au brouillon.
        .onReceive(NotificationCenter.default.publisher(for: .fondationRemoveFromChat)) { note in
            guard let block = note.object as? String, let r = prompt.range(of: block) else { return }
            prompt.removeSubrange(r)
            prompt = prompt.replacingOccurrences(of: "\n\n\n", with: "\n\n").trimmingCharacters(in: .newlines)
        }
    }
}

/// Composer réduit de T3 : une ligne cliquable "Expand composer" et le bouton d'envoi.
struct CollapsedComposerBar: View {
    @Environment(\.colorScheme) private var scheme
    let prompt: String
    let placeholder: String
    /// T3 : "Open composer to compact and send" quand l'envoi compacte d'abord.
    var sendLabel = "Submit message"
    let onExpand: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onExpand) {
                Text(prompt.trimmingCharacters(in: .whitespaces).isEmpty ? placeholder : prompt)
                    .font(.system(size: 14))
                    .foregroundStyle(prompt.isEmpty ? T3.fgMuted(scheme) : T3.fg(scheme))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Expand composer")
            .help("Expand composer")
            Button(action: onExpand) {
                T3Icon(name: .submit, size: 14, color: T3.fgMuted(scheme))
                    .frame(width: 32, height: 32)
                    .background(T3.fg(scheme).opacity(0.12))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(sendLabel)
            .help(sendLabel)
        }
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .padding(.vertical, 8)
        .fondationGlass(RoundedRectangle(cornerRadius: 16, style: .continuous),
                        fallback: T3.newComposerBg(scheme), border: T3.newComposerBorder(scheme))
    }
}

// MARK: - Pile de bannières (ComposerBanner de T3)

struct ComposerNotice: Identifiable {
    enum Variant { case info, warning, error }
    let id: String
    var variant: Variant = .info
    var icon: String
    var spinning = false
    var title: String
    var description: String?
    var actionTitle: String?
    var action: (() -> Void)?
    var dismissLabel: String?
    var onDismiss: (() -> Void)?
}

struct ComposerBannerStack: View {
    @Bindable var cx: ComposerExtras
    let store: FondationStoreViewModel

    private var notices: [ComposerNotice] {
        var out: [ComposerNotice] = []
        if cx.heldText != nil {
            out.append(ComposerNotice(
                id: "held-composer-send", icon: "", spinning: true,
                title: "Sending message", description: "Edit or press Esc to cancel",
                actionTitle: "Cancel", action: { cx.cancelHeld() }))
        }
        // Coupure : plus de grosse carte au-dessus du composer. La ligne fine du fil (ReconnectLine,
        // après 3 s) et la pastille de la sidebar suffisent, comme sur l'iPhone.
        if let tid = store.selectedThreadId, cx.freshSessionThreads.contains(tid) {
            out.append(ComposerNotice(
                id: "fresh-session", icon: "arrow.counterclockwise",
                title: "Your next message starts a fresh session",
                description: "The agent won't see earlier messages in this thread.",
                dismissLabel: "Keep the current session", onDismiss: { cx.freshSessionThreads.remove(tid) }))
        }
        if let q = cx.replyQuote {
            let excerpt = q.replacingOccurrences(of: "\n", with: " ")
            out.append(ComposerNotice(
                id: "reply-to", icon: "arrowshape.turn.up.left",
                title: "Replying to", description: String(excerpt.prefix(120)),
                dismissLabel: "Cancel reply", onDismiss: { cx.replyQuote = nil }))
        }
        if let forced = debugEnv["FONDATION_NOTICE"], !cx.dismissed.contains("debug") {
            out.append(ComposerNotice(
                id: "debug", variant: .warning, icon: "exclamationmark.triangle",
                title: "Worktree setup warning", description: forced,
                onDismiss: { cx.dismissed.insert("debug") }))
        }
        return out
    }

    var body: some View {
        let list = notices
        if !list.isEmpty {
            VStack(spacing: 6) {
                ForEach(list) { ComposerNoticeRow(notice: $0) }
            }
        }
    }
}

struct ComposerNoticeRow: View {
    @Environment(\.colorScheme) private var scheme
    let notice: ComposerNotice
    @State private var showDetails = false

    private var tint: Color {
        switch notice.variant {
        case .info: T3.fgMuted(scheme)
        case .warning: FondationPalette.amber
        case .error: T3.removed
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 8) {
                Group {
                    if notice.spinning {
                        ProgressView().controlSize(.small).scaleEffect(0.7)
                    } else {
                        Image(systemName: notice.icon).font(.system(size: 13)).foregroundStyle(tint)
                    }
                }
                .frame(width: 16, height: 16)
                Text(notice.title)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(T3.fg(scheme))
                    .lineLimit(1)
                    .layoutPriority(1)
                if let d = notice.description {
                    Text(d)
                        .font(.system(size: 14))
                        .foregroundStyle(T3.fgMuted(scheme))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if notice.id != "reply-to" {
                    Button { showDetails.toggle() } label: {
                        Image(systemName: "info.circle")
                            .font(.system(size: 13))
                            .foregroundStyle(T3.fgMuted(scheme))
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Show details: \(notice.title)")
                    .help("Show details")
                    .popover(isPresented: $showDetails, arrowEdge: .top) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(notice.title).font(.system(size: 13, weight: .medium))
                            Text(d).font(.system(size: 13)).foregroundStyle(.secondary)
                        }
                        .padding(12).frame(maxWidth: 360, alignment: .leading)
                    }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let t = notice.actionTitle, let a = notice.action {
                Button(t, action: a)
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(T3.fg(scheme))
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .contentShape(Rectangle())
                    .background(RoundedRectangle(cornerRadius: 6).fill(T3.fg(scheme).opacity(0.04)))
            }
            if let dismiss = notice.onDismiss {
                Button(action: dismiss) {
                    T3Icon(name: .x, size: 14, color: T3.fgMuted(scheme))
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(notice.dismissLabel ?? "Dismiss warning")
                .help(notice.dismissLabel ?? "Dismiss warning")
            }
        }
        .padding(.leading, 20)
        .padding(.trailing, 8)
        .padding(.vertical, 8)
        .frame(minHeight: 48)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(T3.newComposerBg(scheme)))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(
            notice.variant == .info ? T3.newComposerBorder(scheme) : tint.opacity(0.35), lineWidth: 1))
        .accessibilityElement(children: .contain)
    }
}

// MARK: - Barre lecture seule (ReadOnlyComposerBar)

struct ReadOnlyComposerBar: View {
    @Environment(\.colorScheme) private var scheme
    let label: String
    let via: String
    let working: Bool

    /// Thread d'une autre machine, ouvert en invité. Fondation ne sert pas encore de thread lié :
    /// la barre ne s'affiche que si `FONDATION_READONLY=<machine>` est posé.
    static func state(_ store: FondationStoreViewModel) -> (label: String, via: String, working: Bool)? {
        guard let machine = debugEnv["FONDATION_READONLY"], store.selectedThreadId != nil else { return nil }
        return (machine, debugEnv["FONDATION_READONLY_VIA"] ?? "link", store.selectedThread?.runState.isWorking == true)
    }

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 8) {
                T3Icon(name: .lock, size: 16, color: T3.fgMuted(scheme))
                Text("Read-only").font(.system(size: 14, weight: .medium)).foregroundStyle(T3.fg(scheme))
            }
            Text(working ? "On \(label) via \(via) · Working" : "On \(label) via \(via)")
                .font(.system(size: 14))
                .foregroundStyle(T3.fgMuted(scheme))
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.leading, 20)
        .padding(.trailing, 8)
        .padding(.vertical, 8)
        .frame(minHeight: 48)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(T3.newComposerBg(scheme)))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(T3.newComposerBorder(scheme), lineWidth: 1))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Read-only")
    }
}

// MARK: - Bascule de compaction

struct CompactionToggle: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var cx: ComposerExtras
    let tokens: Int

    var body: some View {
        let t = ComposerExtras.formatTokens(tokens)
        let keep = cx.keepFullHistory
        Button { cx.keepFullHistory.toggle() } label: {
            HStack(spacing: 6) {
                Image(systemName: keep ? "archivebox" : "rectangle.compress.vertical")
                    .font(.system(size: 12))
                    .foregroundStyle(T3.fgMuted(scheme))
                Text(keep ? "Keep" : "Compact").foregroundStyle(T3.fg(scheme).opacity(0.8))
                Text(t).foregroundStyle(T3.fgMuted(scheme))
            }
            .font(.system(size: 14, weight: .medium))
            .monospacedDigit()
            .padding(.horizontal, 8)
            .frame(height: 28)
            .background(RoundedRectangle(cornerRadius: 8).fill(keep ? .clear : T3.fg(scheme).opacity(0.06)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Compact \(t) tokens of history before sending")
        .accessibilityValue(keep ? "off" : "on")
        .help(keep ? "Next send keeps all \(t) tokens.\nClick to compact first"
                   : "Next send compacts \(t) tokens first.\nClick to keep full history")
    }
}

// MARK: - More composer controls

/// Débordement de la disposition compacte : le menu des permissions.
struct MoreComposerControlsButton: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.composerCompact) private var compact
    @Binding var permission: PermissionMode
    @State private var open = false

    var body: some View {
        if compact {
            Button { open.toggle() } label: {
                T3Icon(name: .more, size: 16, color: T3.fgMuted(scheme))
                    .frame(width: 28, height: 28)
                    .background(open ? T3.fg(scheme).opacity(0.06) : .clear)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("More composer controls")
            .help("More composer controls")
            .t3Popover(isPresented: $open, id: "moreComposerControls", placement: .aboveLeading) {
                PermissionsPanel(mode: $permission) { open = false }
            }
        }
    }
}

// MARK: - Glisser-déposer dans le composer

struct ComposerDropTarget: ViewModifier {
    @Bindable var cx: ComposerExtras
    let store: FondationStoreViewModel
    @Binding var attachments: [AssetRef]
    @Binding var prompt: String

    func body(content: Content) -> some View {
        content
            .onDrop(of: [.fileURL, .text], isTargeted: $cx.dropTargeted) { providers in
                handle(providers)
            }
            .overlay {
                if cx.dropTargeted || debugEnv["FONDATION_DROP_OVERLAY"] == "1" {
                    DropFilesOverlay()
                        .transition(.opacity.combined(with: .scale(scale: 0.97)))
                }
            }
            .animation(.spring(response: 0.3, dampingFraction: 0.75), value: cx.dropTargeted)
            .task { await injectTestDrop() }
            .onAppear { ComposerPasteMonitor.shared.install { pb in paste(from: pb) } }
            .task { await injectTestPaste() }
            // "Add to chat" de l'aperçu d'image : le fichier (annoté ou non) devient une pièce jointe.
            .onReceive(NotificationCenter.default.publisher(for: .fondationAttachFileToChat)) { note in
                guard let url = note.object as? URL else { return }
                Task { await attach(url) }
            }
    }

    /// T3 : coller des images ou des fichiers dans le composer les joint. Renvoie `false` s'il n'y a
    /// que du texte (le collage normal du champ s'applique alors).
    @MainActor private func paste(from pb: NSPasteboard) -> Bool {
        let urls = (pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        if !urls.isEmpty {
            Task { for u in urls { await attach(u) } }
            return true
        }
        if let text = pb.string(forType: .string), LargePaste.shouldAttach(text) {
            let name = LargePaste.nextName(taken: Set(attachments.map(\.filename)))
            guard let url = MacAttachmentIntake.temporaryFile(data: Data(text.utf8), name: name) else { return false }
            Task { attachments += await AttachmentUploads.shared.upload([url], store: store) }
            let size = ByteCountFormatter.string(fromByteCount: Int64(text.utf8.count), countStyle: .file)
            _ = ToastCenter.shared.show(.info, "Large paste attached as \(name)",
                                        description: "\(size) · Use ⌘⇧V to keep a large paste inline.")
            return true
        }
        let imageTypes: [(NSPasteboard.PasteboardType, String, String)] = [(.png, "image/png", "png"), (.tiff, "image/tiff", "png")]
        for (type, _, ext) in imageTypes {
            // TIFF (seul format de certaines apps) devient PNG : les providers ne lisent pas le TIFF.
            if let raw = pb.data(forType: type),
               let data = type == .tiff ? NSBitmapImageRep(data: raw)?.representation(using: .png, properties: [:]) : raw {
                let stamp = Int(Date().timeIntervalSince1970)
                // Même chemin que les fichiers : progression, limites et Retry (AttachmentUploads).
                guard let url = MacAttachmentIntake.temporaryFile(data: data, name: "Pasted image \(stamp).\(ext)") else { return false }
                Task { attachments += await AttachmentUploads.shared.upload([url], store: store) }
                return true
            }
        }
        return false
    }

    /// FONDATION_PASTE_INJECT="/chemin/image.png" : image et fichier écrits dans un presse-papiers nommé,
    /// passés au même chemin que ⌘V (sans toucher au presse-papiers de l'utilisateur).
    @MainActor private func injectTestPaste() async {
        guard let raw = debugEnv["FONDATION_PASTE_INJECT"], !raw.isEmpty else { return }
        try? await Task.sleep(for: .seconds(1.5))
        let pb = NSPasteboard(name: NSPasteboard.Name("fondation.paste.test"))
        for path in raw.split(separator: "|").map(String.init) {
            pb.clearContents()
            if path.hasPrefix("image:"), let data = FileManager.default.contents(atPath: String(path.dropFirst(6))) {
                pb.setData(data, forType: .png)
            } else {
                pb.writeObjects([URL(fileURLWithPath: path) as NSURL])
            }
            _ = paste(from: pb)
            try? await Task.sleep(for: .milliseconds(600))
        }
    }

    /// Test du dépôt sans session de glisser AppKit : FONDATION_DROP_INJECT="/chemin/fichier|thr_id" écrit
    /// ces éléments dans un presse-papiers nommé, en tire des NSItemProvider et les passe à `handle`,
    /// le même chemin que `onDrop`.
    @MainActor private func injectTestDrop() async {
        guard let raw = debugEnv["FONDATION_DROP_INJECT"], !raw.isEmpty else { return }
        try? await Task.sleep(for: .seconds(1.5))
        let pb = NSPasteboard(name: NSPasteboard.Name("fondation.drop.test"))
        pb.clearContents()
        let objects: [NSPasteboardWriting] = raw.split(separator: "|").map { piece in
            let v = String(piece)
            return v.hasPrefix("/") ? URL(fileURLWithPath: v) as NSURL : v as NSString
        }
        pb.writeObjects(objects)
        let providers: [NSItemProvider] = (pb.pasteboardItems ?? []).compactMap { item in
            if let s = item.string(forType: .fileURL), let url = URL(string: s) { return NSItemProvider(object: url as NSURL) }
            if let s = item.string(forType: .string) { return NSItemProvider(object: s as NSString) }
            return nil
        }
        cx.dropTargeted = true
        try? await Task.sleep(for: .seconds(1))
        cx.dropTargeted = false
        _ = handle(providers)
    }

    private func handle(_ providers: [NSItemProvider]) -> Bool {
        var accepted = false
        for p in providers {
            if p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                accepted = true
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    Task { @MainActor in await attach(url) }
                }
            } else if p.canLoadObject(ofClass: String.self) {
                accepted = true
                _ = p.loadObject(ofClass: String.self) { s, _ in
                    guard let s else { return }
                    Task { @MainActor in insertText(s) }
                }
            }
        }
        return accepted
    }

    @MainActor private func attach(_ url: URL) async {
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
            insertText("@" + url.path)
            return
        }
        // Progression, limites T3 et Retry dans la rangée de puces (AttachmentUploads, MacAttachmentTray.swift).
        AttachmentUploads.shared.onAttached = { attachments += $0 }
        attachments += await AttachmentUploads.shared.upload([url], store: store)
    }

    /// Un thread glissé depuis la sidebar arrive comme son identifiant : il devient un lien de contexte.
    @MainActor private func insertText(_ s: String) {
        let all = (store.shell?.activeThreads ?? []) + store.settledThreads
        let piece: String
        if let t = all.first(where: { $0.id == s }) {
            piece = "[\(t.title)](fondation://thread/\(t.id))"
        } else {
            piece = s
        }
        prompt += (prompt.isEmpty || prompt.hasSuffix(" ") || prompt.hasSuffix("\n") ? "" : " ") + piece
    }
}

struct DropFilesOverlay: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color.accentColor.opacity(0.035))
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(0.6), style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
            HStack(spacing: 8) {
                T3Icon(name: .attach, size: 16, color: .accentColor)
                Text("Drop files to attach")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(T3.fg(scheme))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(Capsule().fill(T3.canvas(scheme).opacity(0.95)))
            .overlay(Capsule().strokeBorder(Color.accentColor.opacity(0.25), lineWidth: 1))
            .shadow(color: .black.opacity(0.25), radius: 10, y: 4)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.updatesFrequently)
        }
        .padding(8)
        .allowsHitTesting(false)
    }
}

// MARK: - Timeline : "Scroll to end" et bannière fournisseur

struct TimelineExtras: ViewModifier {
    let proxy: ScrollViewProxy
    let store: FondationStoreViewModel
    /// Hauteur du composer flottant posé sur le bas du fil : le bouton "Scroll to end" se pose au-dessus.
    var bottomInset: CGFloat = 0
    @State private var atBottom = true

    func body(content: Content) -> some View {
        content
            .environment(\.timelineContext, TimelineContext(page: store.currentPage))
            // "Run in terminal" des blocs shell : terminal intégré du thread, comme T3 (agit sur la machine :
            // jamais pressé par le robot).
            .environment(\.markdownRunInTerminal, { cmd in TerminalRunQueue.run(cmd) })
            // Plan actions ▸ "Save to workspace" : écrit le plan dans le projet du thread.
            .environment(\.planSaveToWorkspace, { path, content in
                guard let pid = store.currentPage?.thread.projectId else { return }
                Task { await PlanWorkspaceSave.save(store: store, projectId: pid, path: path, content: content) }
            })
            .onScrollGeometryChange(for: Bool.self) { g in
                g.contentOffset.y + g.containerSize.height >= g.contentSize.height - 60
            } action: { _, v in
                atBottom = v
            }
            .overlay(alignment: .bottom) {
                if !atBottom {
                    ScrollToEndButton { withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("bottom", anchor: .bottom) } }
                        .padding(.bottom, 12 + bottomInset)
                        .transition(.opacity)
                }
            }
            // Coin haut droit : hors de la colonne de texte du fil et loin du composer.
            .overlay(alignment: .topTrailing) {
                ProviderStatusBanner(store: store).padding(.top, 12)
            }
            // "Jump to current" (ReadAloudBar) : défile jusqu'au message lu.
            .onChange(of: VoiceController.active?.jumpRequest) { _, _ in
                guard let text = VoiceController.active?.currentText,
                      let item = store.currentPage?.items.last(where: { $0.kind.text == text }) else { return }
                withAnimation { proxy.scrollTo(item.id, anchor: .center) }
            }
            .task(id: store.baseURL) { MacActiveDaemon.track(store) }
            .task(id: store.currentPage?.thread.id) {
                // Capture : remonte en haut du fil pour montrer "Scroll to end".
                guard debugEnv["FONDATION_SCROLL_TOP"] == "1", let first = store.currentPage?.items.first?.id else { return }
                try? await Task.sleep(for: .milliseconds(900))
                proxy.scrollTo(first, anchor: .top)
            }
    }
}

struct ScrollToEndButton: View {
    @Environment(\.colorScheme) private var scheme
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "arrow.down").font(.system(size: 11, weight: .medium))
                Text("Scroll to end").font(.system(size: 12, weight: .medium))
            }
            .foregroundStyle(T3.fg(scheme))
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(T3.fg(scheme).opacity(0.1), lineWidth: 1))
            .shadow(color: .black.opacity(0.2), radius: 6, y: 2)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Scroll to end")
    }
}

/// Carte flottante de l'état du fournisseur du thread : "<Provider> is not set up on this computer"
/// (Set up, Not now) ou "<Provider> is unavailable" (Open provider setup, Refresh), puis
/// "<Provider> is ready" quand il revient. Elle flotte en haut à droite du fil, hors de la colonne de
/// texte, avec le logo du fournisseur. Ne s'affiche que si le démon ne trouve vraiment pas le
/// fournisseur (binaire introuvable après la résolution du PATH). Fermée, elle ne revient pour ce
/// fournisseur qu'après un changement de son état (version, disponibilité, connexion).
struct ProviderStatusBanner: View {
    @Environment(\.colorScheme) private var scheme
    let store: FondationStoreViewModel
    @State private var refreshing = false
    /// Fournisseurs vus indisponibles ; celui du thread qui redevient prêt montre "<Provider> is ready".
    @State private var wasUnavailable: Set<String> = []
    @State private var ready: ProviderInstanceStatus?
    /// Bascule pour relire les fermetures mémorisées (UserDefaults) après un clic.
    @State private var dismissTick = 0

    static func dismissKey(_ id: String) -> String { "providerBannerDismissed.\(id)" }

    /// Signature de l'état montré : une fermeture vaut pour cet état seulement.
    static func signature(_ p: ProviderInstanceStatus) -> String {
        "\(p.available)|\(p.version ?? "")|\(p.authRequired ?? "")|\(p.binary ?? "")"
    }

    private func isDismissed(_ p: ProviderInstanceStatus) -> Bool {
        _ = dismissTick
        return UserDefaults.standard.string(forKey: Self.dismissKey(p.instanceId)) == Self.signature(p)
    }

    private func dismiss(_ p: ProviderInstanceStatus) {
        UserDefaults.standard.set(Self.signature(p), forKey: Self.dismissKey(p.instanceId))
        withAnimation(.easeOut(duration: 0.18)) { dismissTick += 1 }
    }

    private var provider: ProviderInstanceStatus? {
        let id = store.selectedThread?.providerInstanceId
        if debugEnv["FONDATION_PROVIDER_BANNER"] != nil, let p = store.providers.first(where: { $0.instanceId == id }) ?? store.providers.first {
            return p
        }
        guard let id, let p = store.providers.first(where: { $0.instanceId == id }), !p.available else { return nil }
        return p
    }

    var body: some View {
        Group {
            if let p = provider, debugEnv["FONDATION_PROVIDER_BANNER"] != nil || !isDismissed(p) {
                errorCard(p).transition(.move(edge: .top).combined(with: .opacity))
            } else if let r = ready, r.instanceId == store.selectedThread?.providerInstanceId {
                readyCard(r)
                    .transition(.opacity)
                    // Annonce courte : se ferme seule.
                    .task(id: r.instanceId) {
                        try? await Task.sleep(for: .seconds(6))
                        withAnimation(.easeOut(duration: 0.2)) { ready = nil }
                    }
            }
        }
        .animation(.snappy(duration: 0.25), value: provider?.instanceId)
        .onChange(of: store.providers) { _, list in
            for p in list {
                if !p.available { wasUnavailable.insert(p.instanceId) }
                else if wasUnavailable.remove(p.instanceId) != nil { ready = p }
            }
        }
    }

    private func logo(_ p: ProviderInstanceStatus) -> some View {
        ProviderAccountMark(name: p.label, appearance: p.appearance, badgeSize: 10) {
            AgentLogo(id: p.logoKey, label: p.label, size: 22)
        }
        .frame(width: 22, height: 22)
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(14)
            .frame(width: 340, alignment: .leading)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(T3.fg(scheme).opacity(0.1), lineWidth: 0.5))
            .shadow(color: .black.opacity(scheme == .dark ? 0.45 : 0.16), radius: 18, y: 8)
            .shadow(color: .black.opacity(0.08), radius: 2, y: 1)
            .padding(.trailing, 16)
    }

    private func closeButton(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            T3Icon(name: .x, size: 11, color: T3.fgMuted(scheme)).frame(width: 20, height: 20).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Dismiss")
        .accessibilityLabel(label)
    }

    /// T3 : carte "provider ready" après une installation ou une connexion réussie.
    private func readyCard(_ p: ProviderInstanceStatus) -> some View {
        card {
            HStack(alignment: .top, spacing: 12) {
                logo(p)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        Image(systemName: "checkmark.circle.fill").font(.system(size: 12)).foregroundStyle(T3.done)
                        Text("\(p.label) is ready").font(.system(size: 13.5, weight: .semibold)).foregroundStyle(T3.fg(scheme))
                    }
                    Text(p.version.map { "Version \($0). New messages use it." } ?? "New messages use it.")
                        .font(.system(size: 12.5)).foregroundStyle(T3.fgMuted(scheme))
                }
                Spacer(minLength: 0)
                closeButton("Dismiss \(p.label) provider ready") { ready = nil }
            }
        }
    }

    private func errorCard(_ p: ProviderInstanceStatus) -> some View {
        let installed = debugEnv["FONDATION_PROVIDER_BANNER"].map { $0 == "error" } ?? (p.version != nil)
        return card {
            HStack(alignment: .top, spacing: 12) {
                logo(p)
                VStack(alignment: .leading, spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(installed ? "\(p.label) is unavailable" : "\(p.label) is not set up on this computer")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(T3.fg(scheme))
                            .fixedSize(horizontal: false, vertical: true)
                        Text(installed ? "It stopped answering its status check. Open its settings to see why."
                                       : "Install it and sign in. It takes about a minute.")
                            .font(.system(size: 12.5)).foregroundStyle(T3.fgMuted(scheme))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 8) {
                        Button(installed ? "Open provider setup" : "Set up \(p.label)") { ComposerCommands.post("settings") }
                            .buttonStyle(.plain)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(OnbColor.onAccent(scheme))
                            .padding(.horizontal, 10).frame(height: 26)
                            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(OnbColor.accent(scheme)))
                        if installed {
                            Button {
                                refreshing = true
                                Task { await store.refreshProviders(); refreshing = false }
                            } label: {
                                HStack(spacing: 4) {
                                    T3Icon(name: .refresh, size: 11, color: T3.fgMuted(scheme))
                                    Text(refreshing ? "Refreshing…" : "Refresh")
                                }
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(T3.fg(scheme))
                                .padding(.horizontal, 10).frame(height: 26)
                                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(T3.fg(scheme).opacity(0.07)))
                            }
                            .buttonStyle(.plain)
                            .disabled(refreshing)
                            .accessibilityLabel("Refresh \(p.label) provider status")
                        }
                        Button("Not now") { dismiss(p) }
                            .buttonStyle(.plain)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(T3.fgMuted(scheme))
                            .padding(.horizontal, 6).frame(height: 26)
                            .accessibilityLabel(installed ? "Dismiss \(p.label) provider error" : "Dismiss \(p.label) setup")
                    }
                }
                Spacer(minLength: 0)
                closeButton("Close \(p.label) notice") { dismiss(p) }
            }
        }
    }
}

/// Inscrit le composer affiché auprès des raccourcis ⌘↵ / ⌘⌥↵ (moniteur clavier de `ComposerExtras`).
struct ComposerKeySendRegistrar: View {
    let cx: ComposerExtras
    let send: (_ option: Bool) -> Void
    @State private var owner = UUID()

    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            .onAppear { cx.registerKeySend(owner, send) }
            .onDisappear { cx.unregisterKeySend(owner) }
    }
}


/// Barre de sélection T3 (ReadOnlyThreadTimeline) : "Cite", "Ask in side chat", "Read from here".
struct TimelineSelectionBar: View {
    @Environment(\.colorScheme) private var scheme
    let selection: String
    let onCite: () -> Void
    let onAskSide: () -> Void

    /// T3 : au-delà d'une certaine longueur, "Shorten selection" remplace "Cite".
    private var tooLong: Bool { selection.count > 4000 }

    var body: some View {
        HStack(spacing: 2) {
            item(tooLong ? "Shorten selection" : "Cite", "quote.opening", onCite)
                .disabled(tooLong)
                .help(tooLong ? "Selection is too long to cite" : "Cite selection in composer")
            item("Ask in side chat", "bubble.left.and.text.bubble.right", onAskSide)
            item("Read from here", "speaker.wave.2") { SelectionSpeaker.shared.speak(selection) }
        }
        .padding(3)
        .background(RoundedRectangle(cornerRadius: 10).fill(T3.cardBg(scheme)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(T3.cardBorder(scheme), lineWidth: 1))
        .shadow(color: .black.opacity(0.18), radius: 8, y: 2)
        // T3 AssistantSelectionToolbar : role="toolbar", aria-label "Selection actions".
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Selection actions")
        .frame(maxWidth: .infinity, alignment: .center)
    }

    private func item(_ title: String, _ icon: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.system(size: 12.5, weight: .medium))
                .padding(.horizontal, 9).padding(.vertical, 5)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(T3.fg(scheme))
        .accessibilityLabel(title)
    }
}

/// Lecture à voix haute de la sélection ("Read from here").
@MainActor final class SelectionSpeaker {
    static let shared = SelectionSpeaker()
    private let synth = AVSpeechSynthesizer()
    func speak(_ text: String) {
        synth.stopSpeaking(at: .immediate)
        synth.speak(AVSpeechUtterance(string: text))
    }
}

/// Actions au survol d'une ligne de thread groupée par projet (T3 : "Snooze thread" ▸ menu, "Settle thread").
struct GroupedRowHoverActions<Choices: View>: View {
    @Environment(\.colorScheme) private var scheme
    @ViewBuilder let snooze: () -> Choices
    let settle: () -> Void

    var body: some View {
        HStack(spacing: 2) {
            Menu { snooze() } label: {
                Image(systemName: "clock").font(.system(size: 11)).foregroundStyle(T3.textMuted(scheme))
                    .frame(width: 22, height: 18).contentShape(Rectangle())
                    .accessibilityLabel("Snooze thread")
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .help("Snooze thread")
            .accessibilityLabel("Snooze thread")
            Button(action: settle) {
                Image(systemName: "checkmark.circle").font(.system(size: 11)).foregroundStyle(T3.textMuted(scheme))
                    .frame(width: 22, height: 18).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Settle thread")
            .accessibilityLabel("Settle thread")
        }
    }
}


/// T3 "Choose models" : libellé du sélecteur en sélection multiple.
enum MultiModelLabel {
    static func text(_ ids: [String], models: [ModelOption]) -> String {
        let names = ids.map { id in models.first(where: { $0.id == id })?.shortLabel ?? id }
        if names.isEmpty { return "Choose models" }
        if names.count > 2 { return "\(names.prefix(2).joined(separator: ", ")), \(names.count - 2) more" }
        return names.joined(separator: ", ")
    }
}

/// Envoi T3 "Choose models" : un thread par modèle (worktree dédié), même message, même titre.
@MainActor enum MultiModelSend {
    static func run(store: FondationStoreViewModel, cx: ComposerExtras, projectId: String, text: String,
                    attachments: [AssetRef], fallbackProvider: String, runtimeMode: String, interactionMode: String) async {
        let ids = cx.multiModels
        cx.multiModels = []
        let base = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(48))
        let models = ModelOption.merged(with: store.providers)
        for id in ids {
            let name = models.first(where: { $0.id == id })?.shortLabel ?? id
            // T3 (q8) : un modèle dont le fournisseur n'est pas prêt ne part pas.
            let owners = store.providers.filter { $0.models.contains(where: { $0.id == id }) }
            if !owners.isEmpty, !owners.contains(where: \.available) {
                ToastCenter.shared.show(.error, "Provider for \(name) is unavailable.")
                continue
            }
            let provider = owners.first(where: \.available)?.instanceId ?? fallbackProvider
            let tid = await store.createThread(
                projectId: projectId,
                title: base.isEmpty ? name : "\(base) (\(name))",
                provider: provider,
                modelId: id,
                runtimeMode: runtimeMode,
                interactionMode: interactionMode,
                useWorktree: true
            )
            await store.sendTurn(text: text, threadId: tid, attachments: attachments, provider: provider,
                                 modelId: id, runtimeMode: runtimeMode, interactionMode: interactionMode)
        }
    }
}


// MARK: - "Use suggested prompt" (Tab)

/// Texte fantôme T3 dans le composer vide + puce "⇥ Tab" ("Use suggested prompt") ; Tab l'insère.
struct ComposerSuggestedPrompt: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    @Bindable var cx: ComposerExtras
    let store: FondationStoreViewModel
    @Binding var text: String

    func body(content: Content) -> some View {
        let s = cx.visibleSuggestion(store: store, text: text)
        content
            .overlay(alignment: .topLeading) {
                if let s {
                    HStack(spacing: 8) {
                        Text(s)
                            .font(.system(size: 14))
                            .foregroundStyle(T3.fgMuted(scheme))
                            .lineLimit(1)
                        Button { text = s } label: {
                            Text("⇥ Tab")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(T3.fgMuted(scheme))
                                .padding(.horizontal, 5)
                                .frame(height: 18)
                                .overlay(RoundedRectangle(cornerRadius: 4).stroke(T3.fg(scheme).opacity(0.12), lineWidth: 1))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Use suggested prompt")
                        .accessibilityLabel("Use suggested prompt")
                    }
                    .allowsHitTesting(true)
                }
            }
            .onKeyPress(.tab) {
                guard let s = cx.visibleSuggestion(store: store, text: text) else { return .ignored }
                text = s
                return .handled
            }
            .task(id: "\(store.selectedThreadId ?? "")#\(store.selectedThread?.lastSeq ?? 0)#\(store.selectedThread?.runState.isWorking == true)") {
                await cx.refreshSuggestion(store: store)
            }
    }
}

extension View {
    func composerSuggestedPrompt(cx: ComposerExtras, store: FondationStoreViewModel, text: Binding<String>) -> some View {
        modifier(ComposerSuggestedPrompt(cx: cx, store: store, text: text))
    }
}

/// Grand collage de texte (T3 `foldPastedText`) : au-delà de 32 768 caractères ou octets, le texte est joint
/// en `pasted-text.txt` (puis `pasted-text-2.txt`…) au lieu d'être inséré dans le composer.
enum LargePaste {
    static let limit = 32_768

    static func shouldAttach(_ text: String) -> Bool {
        !text.isEmpty && (text.count >= limit || text.utf8.count >= limit)
    }

    static func nextName(taken: Set<String>) -> String {
        let lower = Set(taken.map { $0.lowercased() })
        if !lower.contains("pasted-text.txt") { return "pasted-text.txt" }
        var n = 2
        while lower.contains("pasted-text-\(n).txt") { n += 1 }
        return "pasted-text-\(n).txt"
    }
}

/// ⌘V dans la fenêtre : si le presse-papiers porte des fichiers ou une image, le composer visible
/// les joint et l'événement est consommé ; sinon le collage de texte suit son cours.
@MainActor
final class ComposerPasteMonitor {
    static let shared = ComposerPasteMonitor()
    private var handler: ((NSPasteboard) -> Bool)?
    private var monitor: Any?

    func install(_ handler: @escaping (NSPasteboard) -> Bool) {
        self.handler = handler
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            let mods = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
            // ⌘⇧V (T3) : coller le texte en ligne, même long.
            if mods == [.command, .shift], e.charactersIgnoringModifiers?.lowercased() == "v",
               let tv = NSApp.keyWindow?.firstResponder as? NSTextView, tv.isEditable, self?.handler != nil {
                tv.pasteAsPlainText(nil)
                return nil
            }
            guard mods == .command, e.charactersIgnoringModifiers == "v",
                  let tv = NSApp.keyWindow?.firstResponder as? NSTextView, tv.isEditable,
                  let handler = self?.handler else { return e }
            let pb = NSPasteboard.general
            let hasFiles = pb.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
            let hasImage = pb.data(forType: .png) != nil || pb.data(forType: .tiff) != nil
            // T3 : un texte de 32 768 caractères ou octets et plus devient une pièce jointe (⌘⇧V le garde en ligne).
            let largeText = pb.string(forType: .string).map(LargePaste.shouldAttach) ?? false
            guard hasFiles || hasImage || largeText else { return e }
            return handler(pb) ? nil : e
        }
    }
}

/// T3 TriageDraftHero : titre "What went wrong?", machine (infobulle sur ce que fait l'agent) et
/// commande à copier pour un terminal.
struct TriageDraftHero: View {
    @Environment(\.colorScheme) private var scheme
    @State private var copied = false
    static let command = "fondationd doctor"

    var body: some View {
        VStack(spacing: 8) {
            Text("What went wrong?")
                .font(.system(size: 30))
                .kerning(-0.75)
                .foregroundStyle(T3.fg(scheme))
                .frame(height: 36)
                .accessibilityAddTraits(.isHeader)
            HStack(spacing: 6) {
                Text(Host.current().localizedName ?? "This machine")
                    .fontWeight(.medium)
                    .foregroundStyle(T3.fg(scheme))
                    .lineLimit(1)
                    .help("The agent reads Fondation's logs and source here, and asks before it applies a fix or posts anything.")
                Text("·").foregroundStyle(.secondary)
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(Self.command, forType: .string)
                    copied = true
                    Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
                } label: {
                    if copied {
                        Text("Copied")
                    } else {
                        HStack(spacing: 4) {
                            Text("or run")
                            Text(Self.command).font(.system(size: 12, design: .monospaced))
                        }
                    }
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Copy command, for a terminal")
                .accessibilityLabel("Copy command, for a terminal")
            }
            .font(.system(size: 14))
            .frame(height: 24)
        }
        .padding(.bottom, 16)
    }
}

/// T3 : nom du projet dans "What should we build in <project>?" ouvre le sélecteur de projet
/// (`ProjectPickerPanel`, au style de la palette ⌘K) : recherche, projets, « No project », « Add a project… ».
struct DraftProjectPicker: View {
    @Environment(\.colorScheme) private var scheme
    let project: Project
    let projects: [Project]
    /// Raccourci de « New thread without a project », montré sur la ligne « No project ».
    var shortcut: String = ""
    let onPick: (String) -> Void
    let onAdd: () -> Void
    let onStartWithout: () -> Void
    /// FONDATION_OPEN_MENU=projectpicker : ouvert au lancement (captures).
    @State private var open = ProcessInfo.processInfo.environment["FONDATION_OPEN_MENU"] == "projectpicker"
    @State private var hover = false

    var body: some View {
        // Nom du projet souligné, comme sur l'iPhone : on voit tout de suite qu'il ouvre la liste.
        Button { open.toggle() } label: {
            Text(project.name).fontWeight(.medium)
                .underline(true, color: T3.fg(scheme).opacity(hover || open ? 0.7 : 0.3))
        }
            .buttonStyle(.plain)
            .fixedSize()
            .onHover { hover = $0 }
            .help("Choose a project")
            .accessibilityLabel("Project: \(project.name)")
            .t3Popover(isPresented: $open, id: "draft-project-picker", placement: .belowLeading, gap: 6, dx: -12) {
                ProjectPickerPanel(projects: projects, currentId: project.id, noProjectShortcut: shortcut,
                                   onPick: { id in open = false; onPick(id) },
                                   onNoProject: { open = false; onStartWithout() },
                                   onAdd: { open = false; onAdd() },
                                   onClose: { open = false })
            }
    }
}

// MARK: - Bouton d'arrêt du composer (T3 : aria "Stop generation" / "Stopping", infobulle "Interrupt" / "Stopping…")

extension View {
    /// Libellés T3 du bouton carré rouge affiché pendant un tour quand le champ est vide.
    func stopGenerationButtonStyle(stopping: Bool) -> some View {
        self.disabled(stopping)
            .opacity(stopping ? 0.6 : 1)
            .help(stopping ? "Stopping…" : "Interrupt")
            .accessibilityLabel(stopping ? "Stopping" : "Stop generation")
    }
}

// MARK: - Add to another machine


/// T3 AddProjectToMachineDialog ("Add to another machine" du menu Run on) : clone le projet sur une
/// autre machine liée et y recopie les fichiers locaux que git ne suit pas.
/// Libellés repris du bundle T3 : "Clone <projet> and bring the local files git does not track.",
/// "This machine", "git clone", "+ N files" / "no files", "Machine to add the project to",
/// "No machine available", "Clone over" (SSH / HTTPS, "Clone protocol"), "Folder on <machine>",
/// "Copy ignored files" ("N of M", All / None, "Search ignored files"), "Cancel", "Clone to <machine>".
struct AddProjectToMachineDialog: View {
    @Environment(\.colorScheme) private var scheme
    let project: Project
    let sourceLabel: String
    let sourceBase: URL
    let machines: [PeerLink]
    let onClose: () -> Void
    let onCloned: (PeerLink, AddedProject) -> Void

    @State private var targetId: String?
    @State private var protocolChoice: String = "ssh"
    @State private var folder: String?
    @State private var source: CloneSource?
    @State private var loadError: String?
    @State private var query = ""
    @State private var queried: [CloneSource.File]?
    @State private var selected: Set<String>?
    @State private var starting = false
    @State private var error: String?

    private var target: PeerLink? { machines.first { $0.environmentId == targetId } ?? machines.first }
    private var remoteBase: String? { source?.remoteUrl }
    private var cloneURL: String? {
        switch protocolChoice {
        case "ssh": return source?.sshUrl ?? remoteBase
        case "https": return source?.httpsUrl ?? remoteBase
        default: return remoteBase
        }
    }
    private var defaultFolder: String {
        let root = project.rootPath as NSString
        return (root.deletingLastPathComponent as NSString).appendingPathComponent(root.lastPathComponent)
    }
    private var destination: String { folder ?? defaultFolder }
    private var allFiles: [CloneSource.File] { source?.files ?? [] }
    private var shown: [CloneSource.File] { query.trimmingCharacters(in: .whitespaces).isEmpty ? allFiles : (queried ?? []) }
    private var picked: Set<String> { selected ?? Set(allFiles.filter { !$0.overLimit }.prefix(200).map(\.path)) }

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.opacity(0.64).ignoresSafeArea().onTapGesture(perform: onClose)
            GeometryReader { geo in
                VStack(alignment: .leading, spacing: 16) {
                    header
                    flow
                    cloneOver
                    folderField
                    ignoredFiles
                    if let error { Text(error).font(.system(size: 13)).foregroundStyle(T3.removed) }
                    HStack {
                        Spacer()
                        SidebarDialogButton(title: "Cancel", action: onClose)
                        SidebarDialogButton(title: starting ? "Starting…" : (target.map { "Clone to \($0.name)" } ?? "Clone to machine"),
                                            primary: true, action: submit)
                            .disabled(starting || target == nil || source == nil)
                            .opacity(starting || target == nil || source == nil ? 0.5 : 1)
                    }
                }
                .padding(20)
                .frame(width: 520, alignment: .leading)
                .t3PopoverChrome(radius: 12)
                .frame(maxWidth: .infinity)
                .padding(.top, (geo.size.height * 0.12).rounded())
            }
            Button("", action: onClose).keyboardShortcut(.cancelAction).opacity(0).frame(width: 0, height: 0)
        }
        .ignoresSafeArea()
        .task { await load() }
        .task(id: query) { await search() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Add to another machine")
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Add to another machine").font(.system(size: 16, weight: .semibold)).foregroundStyle(T3.textStrong(scheme))
            (Text("Clone ") + Text(project.name).fontWeight(.semibold) + Text(" and bring the local files git does not track."))
                .font(.system(size: 13)).foregroundStyle(T3.fgMuted(scheme))
        }
    }

    private var flow: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Label(sourceLabel.isEmpty ? "This machine" : sourceLabel, systemImage: "laptopcomputer")
                    .font(.system(size: 13, weight: .medium)).lineLimit(1)
                Text(project.rootPath).font(.system(size: 11, design: .monospaced)).foregroundStyle(T3.fgMuted(scheme))
                    .lineLimit(1).truncationMode(.head)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(spacing: 2) {
                Text("git clone")
                Image(systemName: "arrow.right")
                Text(picked.isEmpty ? "no files" : (picked.count == 1 ? "+ 1 file" : "+ \(picked.count) files"))
            }
            .font(.system(size: 11)).foregroundStyle(T3.fgMuted(scheme)).frame(width: 96)
            VStack(alignment: .leading, spacing: 4) {
                if machines.count > 1 {
                    Picker("Machine to add the project to", selection: Binding(get: { target?.environmentId }, set: { targetId = $0; error = nil })) {
                        ForEach(machines) { m in Text(m.name).tag(Optional(m.environmentId)) }
                    }
                    .labelsHidden().controlSize(.small)
                    .accessibilityLabel("Machine to add the project to")
                } else {
                    Label(target?.name ?? "No machine available", systemImage: "desktopcomputer")
                        .font(.system(size: 13, weight: .medium)).lineLimit(1)
                }
                Text(destination).font(.system(size: 11, design: .monospaced)).foregroundStyle(T3.fgMuted(scheme))
                    .lineLimit(1).truncationMode(.head)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var cloneOver: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Clone over").font(.system(size: 13, weight: .medium))
            if source?.sshUrl != nil, source?.httpsUrl != nil {
                Picker("Clone protocol", selection: $protocolChoice) {
                    Text("SSH").tag("ssh")
                    Text("HTTPS").tag("https")
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                .accessibilityLabel("Clone protocol")
            }
            Text(cloneURL ?? (source == nil ? "…" : "No remote")).font(.system(size: 11, design: .monospaced))
                .foregroundStyle(T3.fgMuted(scheme)).lineLimit(1).truncationMode(.middle)
        }
    }

    private var folderField: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(target.map { "Folder on \($0.name)" } ?? "Folder on the other machine").font(.system(size: 13, weight: .medium))
            TextField("", text: Binding(get: { destination }, set: { folder = $0; error = nil }))
                .textFieldStyle(.roundedBorder).font(.system(size: 12, design: .monospaced))
                .accessibilityLabel(target.map { "Folder on \($0.name)" } ?? "Folder on the other machine")
        }
    }

    private var ignoredFiles: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("Copy ignored files").font(.system(size: 13, weight: .medium)).frame(maxWidth: .infinity, alignment: .leading)
                if !allFiles.isEmpty {
                    Text("\(picked.count) of \(source?.total ?? allFiles.count)").font(.system(size: 11)).foregroundStyle(T3.fgMuted(scheme))
                    Button("All") { selected = Set(allFiles.filter { !$0.overLimit }.prefix(200).map(\.path)) }.buttonStyle(.plain).font(.system(size: 12, weight: .medium)).foregroundStyle(T3.fg(scheme))
                    Button("None") { selected = [] }.buttonStyle(.plain).font(.system(size: 12, weight: .medium)).foregroundStyle(T3.fg(scheme))
                }
            }
            TextField("Search ignored files", text: $query).textFieldStyle(.roundedBorder).font(.system(size: 12))
                .accessibilityLabel("Search ignored files")
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    if source == nil {
                        Text(loadError ?? "Finding ignored files…").font(.system(size: 12)).foregroundStyle(T3.fgMuted(scheme))
                    } else if shown.isEmpty {
                        Text(query.isEmpty ? "No ignored files to copy." : "No ignored files match.")
                            .font(.system(size: 12)).foregroundStyle(T3.fgMuted(scheme))
                    }
                    ForEach(shown) { f in
                        Toggle(isOn: Binding(get: { picked.contains(f.path) }, set: { on in
                            var s = picked
                            if on { if s.count < 200 { s.insert(f.path) } } else { s.remove(f.path) }
                            selected = s
                        })) {
                            HStack {
                                Text(f.path).font(.system(size: 12, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Text(f.overLimit ? "Over 1 MB" : ByteCountFormatter.string(fromByteCount: Int64(f.size), countStyle: .file))
                                    .font(.system(size: 11)).foregroundStyle(T3.fgMuted(scheme))
                            }
                        }
                        .toggleStyle(.checkbox).disabled(f.overLimit)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 140)
        }
    }

    private func load() async {
        do { source = try await CloneToMachineAPI.source(base: sourceBase, projectId: project.id) }
        catch { loadError = error.localizedDescription }
        if source?.sshUrl == nil, source?.httpsUrl != nil { protocolChoice = "https" }
    }

    private func search() async {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { queried = nil; return }
        try? await Task.sleep(for: .milliseconds(120))
        guard !Task.isCancelled else { return }
        queried = (try? await CloneToMachineAPI.source(base: sourceBase, projectId: project.id, query: q))?.files ?? []
    }

    private func submit() {
        guard let target, let url = URL(string: target.endpoint), !starting else { return }
        guard !destination.trimmingCharacters(in: .whitespaces).isEmpty else { error = "Choose a folder on the other machine."; return }
        guard let remote = cloneURL else { error = "Could not start the clone."; return }
        starting = true; error = nil
        Task {
            do {
                let added = try await CloneToMachineAPI.clone(source: sourceBase, projectId: project.id, target: url, remoteUrl: remote,
                                                              destinationPath: destination.trimmingCharacters(in: .whitespaces),
                                                              files: Array(picked).sorted())
                onCloned(target, added)
            } catch {
                self.error = error.localizedDescription.isEmpty ? "Could not start the clone." : error.localizedDescription
                starting = false
            }
        }
    }
}

// MARK: - Repositories in the new worktree

/// Choix enregistré par projet (T3 `Fx(project, …)`) : dépôts cochés et branche de départ.
enum WorktreeRepositoriesPrefs {
    static func chosenKey(_ pid: String) -> String { "fondation.worktreeRepos.\(pid)" }
    static func baseKey(_ pid: String) -> String { "fondation.worktreeBaseBranch.\(pid)" }
    static func chosen(_ pid: String) -> [String]? { UserDefaults.standard.stringArray(forKey: chosenKey(pid)) }
    static func setChosen(_ pid: String, _ v: [String]) { UserDefaults.standard.set(v, forKey: chosenKey(pid)) }
    static func base(_ pid: String) -> String { UserDefaults.standard.string(forKey: baseKey(pid)) ?? "" }
    static func setBase(_ pid: String, _ v: String) {
        if v.isEmpty { UserDefaults.standard.removeObject(forKey: baseKey(pid)) } else { UserDefaults.standard.set(v, forKey: baseKey(pid)) }
    }
}

/// T3 "Repositories in the new worktree: <sélection>" (brouillon en New worktree, projet à plusieurs dépôts) :
/// "Filter repositories" (au-delà de 8), "Each gets its own worktree on the thread's branch" ou
/// "Choose the repositories this thread works on", cases par dépôt (nom + chemin relatif),
/// "No repositories match", "Start from this branch where a repository has it" (champ "Base branch",
/// "Each repository's default branch"), "Select all" / "Select none".
struct WorktreeRepositoriesButton: View {
    @Environment(\.colorScheme) private var scheme
    let projectId: String
    let choices: [ProjectRepository]
    @State private var open = ProcessInfo.processInfo.environment["FONDATION_OPEN_MENU"] == "repositories"
    @State private var filter = ""
    @State private var revision = 0

    private var state: RepositorySelection.State {
        let _ = revision
        return RepositorySelection.resolve(choices: choices, chosen: WorktreeRepositoriesPrefs.chosen(projectId))
    }
    private var shown: [ProjectRepository] {
        let q = filter.trimmingCharacters(in: .whitespaces).lowercased()
        return q.isEmpty ? choices : choices.filter { $0.name.lowercased().contains(q) || $0.relativePath.lowercased().contains(q) }
    }

    var body: some View {
        let st = state
        Button { open.toggle() } label: {
            HStack(spacing: 4) {
                T3Icon(name: .folderGit, size: 12, color: st.needsChoice ? T3.hex(0xD9A23B) : T3.fgMuted(scheme))
                Text(st.label).font(.system(size: 12)).foregroundStyle(st.needsChoice ? T3.hex(0xD9A23B) : T3.fgMuted(scheme)).lineLimit(1)
            }
            .padding(.horizontal, 6).frame(height: 24).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityLabel("Repositories in the new worktree: \(st.label)")
        .t3Popover(isPresented: $open, id: "worktreeRepositories", placement: .aboveLeading) {
            VStack(alignment: .leading, spacing: 2) {
                if choices.count > RepositorySelection.autoSelectLimit {
                    TextField("Filter repositories", text: $filter).textFieldStyle(.roundedBorder).font(.system(size: 12))
                        .accessibilityLabel("Filter repositories").padding(.bottom, 4)
                }
                sectionLabel(st.needsChoice ? "Choose the repositories this thread works on" : "Each gets its own worktree on the thread's branch")
                if shown.isEmpty {
                    Text("No repositories match").font(.system(size: 13)).foregroundStyle(T3.fgMuted(scheme)).padding(.horizontal, 8).frame(height: 28)
                }
                ForEach(shown) { r in
                    Toggle(isOn: Binding(get: { st.selected.contains(r.repositoryPath) }, set: { on in
                        let next = choices.compactMap { c -> String? in
                            (c.repositoryPath == r.repositoryPath ? on : st.selected.contains(c.repositoryPath)) ? c.repositoryPath : nil
                        }
                        WorktreeRepositoriesPrefs.setChosen(projectId, next); revision += 1
                    })) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(r.name).font(.system(size: 13))
                            if r.relativePath != r.name && r.relativePath != "." {
                                Text(r.relativePath).font(.system(size: 11)).foregroundStyle(T3.fgMuted(scheme))
                            }
                        }
                    }
                    .toggleStyle(.checkbox).padding(.horizontal, 8).frame(height: 26)
                }
                Divider().padding(.vertical, 4)
                sectionLabel("Start from this branch where a repository has it")
                TextField("Each repository's default branch", text: Binding(get: { WorktreeRepositoriesPrefs.base(projectId) },
                                                                            set: { WorktreeRepositoriesPrefs.setBase(projectId, $0.trimmingCharacters(in: .whitespaces)); revision += 1 }))
                    .textFieldStyle(.roundedBorder).font(.system(size: 12)).padding(.horizontal, 8)
                    .accessibilityLabel("Base branch")
                Divider().padding(.vertical, 4)
                menuButton("Select all", disabled: st.selected.count == choices.count) {
                    WorktreeRepositoriesPrefs.setChosen(projectId, choices.map(\.repositoryPath)); revision += 1
                }
                menuButton("Select none", disabled: st.selected.isEmpty) {
                    WorktreeRepositoriesPrefs.setChosen(projectId, []); revision += 1
                }
            }
            .padding(4)
            .frame(width: 300, alignment: .leading)
            .padding(1)
            .t3PopoverChrome()
        }
    }

    private func sectionLabel(_ t: String) -> some View {
        Text(t).font(.system(size: 12, weight: .medium)).foregroundStyle(T3.fgMuted(scheme))
            .padding(.horizontal, 8).frame(minHeight: 26, alignment: .leading)
    }

    private func menuButton(_ t: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(t).font(.system(size: 13)).foregroundStyle(T3.fg(scheme).opacity(disabled ? 0.4 : 1))
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 8).frame(height: 26).contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(disabled)
    }
}

// MARK: - Question en attente (tiroir T3 au-dessus du composer)

/// État partagé du tiroir de question : option choisie, repli. Remis à zéro à chaque nouvelle demande.
@MainActor @Observable
final class PendingQuestionModel {
    static let shared = PendingQuestionModel()
    var requestId: String?
    var selected: String?
    /// Question à choix multiples (T3 `multiSelect`) : options cochées, envoyées dans l'ordre des options.
    var picked: Set<String> = []
    /// Demande à plusieurs questions (T3 `pendingUserInput.questions`) : question affichée et brouillons.
    var index = 0
    var drafts: [String: PendingUserInputDraft] = [:]
    /// Refus du daemon (réponse incomplète, demande close).
    var error: String?

    /// Question courante d'une demande à plusieurs volets, nil pour une question simple.
    func question(_ item: TurnItem) -> UserInputQuestionDTO? {
        guard let qs = item.kind.questions, !qs.isEmpty else { return nil }
        return qs[min(index, qs.count - 1)]
    }
    var collapsed = false
    /// Envoi en cours (boutons désactivés, comme `isResponding` de T3).
    var responding = false

    /// Réponse des options : l'option choisie, ou les options cochées jointes par ", " (ordre des options).
    func optionAnswer(_ item: TurnItem) -> String? {
        guard item.kind.multiSelect == true else { return selected }
        let chosen = (item.kind.options ?? []).filter { picked.contains($0) }
        return chosen.isEmpty ? nil : chosen.joined(separator: ", ")
    }

    func sync(_ item: TurnItem?) {
        let rid = item?.kind.requestId
        guard rid != requestId else { return }
        requestId = rid
        selected = nil
        picked = []
        index = 0
        drafts = [:]
        error = nil
        collapsed = false
        responding = false
    }
}

/// Logique T3 de la question ouverte (ThreadRouteView : `pending-user-input`).
@MainActor
enum PendingQuestion {
    /// Dernière question sans réponse du thread affiché.
    static func current(_ store: FondationStoreViewModel) -> TurnItem? {
        store.currentPage?.items.last { $0.kind.type == "user_input_request" && $0.kind.answer == nil && $0.kind.requestId != nil }
    }

    /// Placeholder T3 du composer pendant une question.
    static func placeholder(_ store: FondationStoreViewModel, fallback: String) -> String {
        guard let q = current(store) else { return fallback }
        if let mq = PendingQuestionModel.shared.question(q) {
            if mq.options.isEmpty { return "Type your answer" }
            return mq.multiSelect
                ? "Type your own answer, or leave this blank to use the selected options"
                : "Type your own answer, or leave this blank to use the selected option"
        }
        if (q.kind.options ?? []).isEmpty { return "Type your answer" }
        return q.kind.multiSelect == true
            ? "Type your own answer, or leave this blank to use the selected options"
            : "Type your own answer, or leave this blank to use the selected option"
    }

    /// Réponse = texte tapé, sinon option choisie. Renvoie true si la question a pris l'envoi.
    @discardableResult
    static func submit(_ store: FondationStoreViewModel, text: inout String) -> Bool {
        guard let q = current(store), let rid = q.kind.requestId else { return false }
        let m = PendingQuestionModel.shared
        if let mq = m.question(q) {
            // Plusieurs questions : le texte tapé répond à la question affichée, puis suivante ou envoi.
            guard !m.responding else { return true }
            let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !typed.isEmpty, mq.allowsCustomAnswer {
                m.drafts[mq.id] = PendingUserInput.setCustom(mq, m.drafts[mq.id], typed)
                text = ""
            }
            advance(store, item: q)
            return true
        }
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = typed.isEmpty ? (m.optionAnswer(q) ?? "") : typed
        guard !value.isEmpty, !m.responding else { return true }
        text = ""
        answer(store, requestId: rid, value: value)
        return true
    }

    static func answer(_ store: FondationStoreViewModel, requestId: String, value: String) {
        let m = PendingQuestionModel.shared
        m.responding = true
        Task { await store.respondUserInput(requestId: requestId, answer: value) }
    }

    /// Question suivante si la courante est répondue ; à la dernière, envoi des réponses (T3 `onAdvance`).
    static func advance(_ store: FondationStoreViewModel, item: TurnItem) {
        let m = PendingQuestionModel.shared
        guard let qs = item.kind.questions, !qs.isEmpty, let rid = item.kind.requestId, !m.responding else { return }
        let cur = qs[min(m.index, qs.count - 1)]
        if PendingUserInput.answer(cur, m.drafts[cur.id]) == nil && cur.required != false { return }
        if m.index < qs.count - 1 { m.index += 1; return }
        guard let answers = PendingUserInput.answers(qs, m.drafts) else {
            // Une question plus haut attend encore : on y revient.
            if let i = qs.firstIndex(where: { PendingUserInput.answer($0, m.drafts[$0.id]) == nil && $0.required != false }) { m.index = i }
            return
        }
        m.responding = true
        m.error = nil
        Task {
            let err = await store.respondUserInput(threadId: item.threadId, requestId: rid, answers: answers)
            if let err { m.error = err; m.responding = false }
        }
    }

    static func canSubmit(_ store: FondationStoreViewModel, text: String) -> Bool {
        guard let q = current(store) else { return false }
        let m = PendingQuestionModel.shared
        if let mq = m.question(q) {
            return !m.responding && (!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || PendingUserInput.answer(mq, m.drafts[mq.id]) != nil || mq.required == false)
        }
        return !m.responding && (!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || m.optionAnswer(q) != nil)
    }
}

/// Tiroir T3 (`Mw`/`Nw`, `data-chat-composer-top-drawer`) : en-tête repliable (Show/Hide the question
/// and its options, Dismiss question without answering), question, options numérotées 1 à 9.
/// Choisir une option (clic ou chiffre) l'envoie après 200 ms, comme T3 pour une question à choix unique.
struct ComposerPendingQuestionPanel: View {
    @Environment(\.colorScheme) private var scheme
    let store: FondationStoreViewModel
    let item: TurnItem
    @State private var model = PendingQuestionModel.shared
    @State private var keyMonitor: Any?
    @State private var hovered: String?

    private var options: [String] { item.kind.options ?? [] }
    private var multi: Bool { item.kind.multiSelect == true }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if !model.collapsed { questionBody }
        }
        .padding(.bottom, ComposerDrawerStyle.overlap)
        .background(ComposerDrawerSurface())
        .padding(.horizontal, ComposerDrawerStyle.inset)
        .onAppear { model.sync(item); installKeys() }
        .onChange(of: item.kind.requestId) { _, _ in model.sync(item) }
        .onDisappear { removeKeys() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Question")
    }

    /// En-tête T3 : toute la ligne replie/déplie (Show/Hide), la croix est un bouton frère.
    private var header: some View {
        HStack(spacing: 0) {
            Button { model.collapsed.toggle() } label: {
                HStack(spacing: 8) {
                    Text("Question")
                        .font(.system(size: 14))
                        .foregroundStyle(ComposerDrawerStyle.secondary(scheme))
                    if model.collapsed {
                        Rectangle().fill(ComposerDrawerStyle.outline(scheme)).frame(width: 1, height: 12)
                        Text(item.kind.prompt ?? "")
                            .font(.system(size: 14))
                            .foregroundStyle(ComposerDrawerStyle.secondary(scheme))
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Image(systemName: model.collapsed ? "chevron.up" : "chevron.down")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(ComposerDrawerStyle.secondary(scheme))
                        .frame(width: 24, height: 24)
                }
                .padding(.leading, 16)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(model.collapsed ? "Show the question and its options" : "Hide the question and its options")
            .accessibilityLabel(model.collapsed ? "Show the question and its options" : "Hide the question and its options")
            Button {
                guard let rid = item.kind.requestId else { return }
                if item.kind.dismissible == true {
                    model.responding = true
                    Task { if let e = await store.dismissUserInput(threadId: item.threadId, requestId: rid) { model.error = e; model.responding = false } }
                } else {
                    PendingQuestion.answer(store, requestId: rid, value: "")
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(ComposerDrawerStyle.secondary(scheme))
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(model.responding)
            .help("Dismiss question without answering")
            .accessibilityLabel("Dismiss question without answering")
            .padding(.trailing, 16)
        }
    }

    @ViewBuilder private var questionBody: some View {
        if let qs = item.kind.questions, !qs.isEmpty {
            multiQuestionBody(qs)
        } else {
            singleQuestionBody
        }
    }

    /// Demande à plusieurs volets : en-tête de la question, "i of n", options avec description,
    /// "Previous question" ; choix unique : passe à la suivante (ou envoie) 200 ms après le choix.
    private func multiQuestionBody(_ qs: [UserInputQuestionDTO]) -> some View {
        let i = min(model.index, qs.count - 1)
        let q = qs[i]
        let draft = model.drafts[q.id]
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                if !q.header.isEmpty {
                    Text(q.header).font(.system(size: 12, weight: .medium))
                        .foregroundStyle(ComposerDrawerStyle.secondary(scheme))
                }
                if qs.count > 1 {
                    Text("\(i + 1) of \(qs.count)").font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(ComposerDrawerStyle.secondary(scheme))
                }
                Spacer(minLength: 0)
                if i > 0 {
                    Button { model.index = i - 1 } label: {
                        Label("Previous question", systemImage: "chevron.left").font(.system(size: 12))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(ComposerDrawerStyle.secondary(scheme))
                    .disabled(model.responding)
                }
            }
            .padding(.top, 2)
            Text(q.question)
                .font(.system(size: 14))
                .foregroundStyle(ComposerDrawerStyle.text(scheme).opacity(0.85))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 4)
            if q.multiSelect && !q.options.isEmpty {
                Text("Select all that apply")
                    .font(.system(size: 12))
                    .foregroundStyle(ComposerDrawerStyle.secondary(scheme))
                    .padding(.top, 4)
            }
            if !q.options.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(q.options.enumerated()), id: \.offset) { n, opt in
                        multiOptionRow(n, opt, q: q, on: PendingUserInput.isSelected(q, draft, opt.answerValue), last: i == qs.count - 1)
                    }
                }
                .padding(.top, 6)
                .padding(.leading, -8)
            }
            if let e = model.error {
                Text(e).font(.system(size: 12)).foregroundStyle(FondationPalette.diffRed).padding(.top, 4)
            }
        }
        .padding(.leading, 24)
        .padding(.trailing, 16)
        .padding(.bottom, 4)
    }

    private func multiOptionRow(_ n: Int, _ opt: UserInputOptionDTO, q: UserInputQuestionDTO, on: Bool, last: Bool) -> some View {
        Button {
            guard !model.responding, let rid = item.kind.requestId else { return }
            model.drafts[q.id] = PendingUserInput.toggle(q, model.drafts[q.id], opt.answerValue)
            guard !q.multiSelect else { return }
            let idx = model.index
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                guard model.requestId == rid, model.index == idx, !model.responding else { return }
                PendingQuestion.advance(store, item: item)
            }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                ZStack {
                    if q.multiSelect {
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(ComposerDrawerStyle.text(scheme).opacity(0.55), lineWidth: 1)
                        if on {
                            RoundedRectangle(cornerRadius: 4, style: .continuous).fill(ComposerDrawerStyle.text(scheme))
                            Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(T3.canvas(scheme))
                        }
                    } else {
                        Circle().strokeBorder(ComposerDrawerStyle.text(scheme).opacity(0.55), lineWidth: 1)
                        if on {
                            Circle().fill(ComposerDrawerStyle.text(scheme))
                            Circle().fill(T3.canvas(scheme)).frame(width: 6, height: 6)
                        }
                    }
                }
                .frame(width: 16, height: 16)
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
                VStack(alignment: .leading, spacing: 2) {
                    Text(opt.label)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(ComposerDrawerStyle.text(scheme).opacity(on ? 1 : 0.7))
                    if let d = opt.shownDescription {
                        Text(d).font(.system(size: 12)).foregroundStyle(ComposerDrawerStyle.secondary(scheme))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if n < 9 {
                    Text("\(n + 1)")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(ComposerDrawerStyle.secondary(scheme))
                        .frame(minWidth: 18, minHeight: 18)
                        .background(RoundedRectangle(cornerRadius: 4).fill(ComposerDrawerStyle.highlight(scheme)))
                        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(ComposerDrawerStyle.outline(scheme)))
                        .frame(width: 28)
                }
            }
            .padding(.vertical, 6)
            .padding(.leading, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(model.responding)
        .accessibilityLabel(opt.label)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private var singleQuestionBody: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(item.kind.prompt ?? "")
                .font(.system(size: 14))
                .foregroundStyle(ComposerDrawerStyle.text(scheme).opacity(0.85))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 2)
            if multi && !options.isEmpty {
                // PendingUserInputCard : indice des questions à choix multiples.
                Text("Select all that apply")
                    .font(.system(size: 12))
                    .foregroundStyle(ComposerDrawerStyle.secondary(scheme))
                    .padding(.top, 4)
            }
            if !options.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(options.enumerated()), id: \.offset) { i, opt in optionRow(i, opt) }
                }
                .padding(.top, 6)
                .padding(.leading, -8)
            }
        }
        .padding(.leading, 24)
        .padding(.trailing, 16)
        .padding(.bottom, 4)
    }

    private func optionRow(_ i: Int, _ opt: String) -> some View {
        let on = multi ? model.picked.contains(opt) : model.selected == opt
        return Button { choose(opt) } label: {
            HStack(alignment: .center, spacing: 10) {
                if multi {
                    // Case à cocher (choix multiples) au lieu du bouton radio.
                    ZStack {
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(ComposerDrawerStyle.text(scheme).opacity(0.55), lineWidth: 1)
                        if on {
                            RoundedRectangle(cornerRadius: 4, style: .continuous).fill(ComposerDrawerStyle.text(scheme))
                            Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(T3.canvas(scheme))
                        }
                    }
                    .frame(width: 16, height: 16)
                } else {
                ZStack {
                    Circle().strokeBorder(ComposerDrawerStyle.text(scheme).opacity(0.55), lineWidth: 1)
                    if on {
                        Circle().fill(ComposerDrawerStyle.text(scheme))
                        Circle().fill(T3.canvas(scheme)).frame(width: 6, height: 6)
                    }
                }
                .frame(width: 16, height: 16)
                }
                Text(opt)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(ComposerDrawerStyle.text(scheme).opacity(on ? 1 : 0.7))
                    .frame(maxWidth: .infinity, alignment: .leading)
                if i < 9 {
                    Text("\(i + 1)")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(ComposerDrawerStyle.secondary(scheme))
                        .frame(minWidth: 18, minHeight: 18)
                        .background(RoundedRectangle(cornerRadius: 4).fill(ComposerDrawerStyle.highlight(scheme)))
                        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(ComposerDrawerStyle.outline(scheme)))
                        .frame(width: 28)
                }
            }
            .padding(.vertical, 6)
            .padding(.leading, 8)
            .background(RoundedRectangle(cornerRadius: 6).fill(hovered == opt && !on ? ComposerDrawerStyle.highlight(scheme) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(model.responding)
        .onHover { hovered = $0 ? opt : (hovered == opt ? nil : hovered) }
        .accessibilityLabel(opt)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    /// T3 : choix unique, l'option est envoyée 200 ms après le choix. Choix multiples : coche ou décoche,
    /// l'envoi passe par "Submit answer" du composer.
    private func choose(_ opt: String) {
        guard !model.responding, let rid = item.kind.requestId else { return }
        if multi {
            if model.picked.contains(opt) { model.picked.remove(opt) } else { model.picked.insert(opt) }
            return
        }
        model.selected = opt
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            guard model.requestId == rid, model.selected == opt, !model.responding else { return }
            PendingQuestion.answer(store, requestId: rid, value: opt)
        }
    }

    /// T3 : les chiffres 1 à 9 (sans modificateur) choisissent une option tant que le tiroir est déplié.
    private func installKeys() {
        guard keyMonitor == nil else { return }
        let opts = options
        let multiQs = item.kind.questions ?? []
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { ev in
            let mods = ev.modifierFlags.intersection([.command, .control, .option])
            // T3 lit `event.key` : le caractère produit (AZERTY : Maj+2 donne "2").
            guard mods.isEmpty, let ch = ev.characters, ch.count == 1, let n = Int(ch),
                  (1...9).contains(n), ev.window?.attachedSheet == nil else { return ev }
            let repeatKey = ev.isARepeat
            let handled: Bool = MainActor.assumeIsolated {
                let m = PendingQuestionModel.shared
                guard !m.collapsed, !m.responding else { return false }
                if !multiQs.isEmpty {
                    // Plusieurs questions : le chiffre coche l'option de la question affichée.
                    let q = multiQs[min(m.index, multiQs.count - 1)]
                    guard n <= q.options.count else { return false }
                    if !repeatKey {
                        m.drafts[q.id] = PendingUserInput.toggle(q, m.drafts[q.id], q.options[n - 1].answerValue)
                        if !q.multiSelect {
                            let idx = m.index, rid = m.requestId
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                                guard m.requestId == rid, m.index == idx, !m.responding else { return }
                                PendingQuestion.advance(store, item: item)
                            }
                        }
                    }
                    return true
                }
                guard n <= opts.count else { return false }
                if !repeatKey { choose(opts[n - 1]) }
                return true
            }
            return handled ? nil : ev
        }
    }

    private func removeKeys() {
        if let m = keyMonitor { NSEvent.removeMonitor(m) }
        keyMonitor = nil
    }
}

/// Bouton d'envoi T3 pendant une question : "Submit answer" (texte), désactivé sans réponse.
struct ComposerSubmitAnswerButton: View {
    @Environment(\.colorScheme) private var scheme
    let enabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text("Submit answer")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(enabled ? T3.canvas(scheme) : T3.fgMuted(scheme))
                .padding(.horizontal, 16)
                .frame(height: 28)
                .background(Capsule().fill(enabled ? T3.fg(scheme) : T3.fg(scheme).opacity(0.12)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .keyboardShortcut(.return, modifiers: .command)
        .accessibilityLabel("Submit answer")
    }
}

// MARK: - Citation de sélection (T3 AssistantCitationChip + AssistantCitationCommentEditor)

/// Citation posée par "Cite" : texte sélectionné dans une réponse et commentaire facultatif.
@MainActor struct ComposerCitation: Identifiable, Equatable {
    let id = UUID()
    var text: String
    var comment: String = ""

    /// Libellé de la puce : début du texte cité sur une ligne.
    var label: String {
        let one = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        return one.count > 60 ? String(one.prefix(60)) + "…" : one
    }

    /// Texte envoyé : bloc cité Markdown, puis le commentaire.
    var markdown: String {
        let q = ComposerExtras.quoted(text)
        return comment.isEmpty ? q : q + "\n\n" + comment
    }

    /// T3 : "Comments can contain up to N characters" ("Shorten comment" au-delà).
    static let maxComment = 2000
}

/// Puces de citation au-dessus du composer (T3 : `data-assistant-citation-chip`).
struct ComposerCitationChips: View {
    @Bindable var cx: ComposerExtras

    var body: some View {
        if !cx.citations.isEmpty {
            HStack(spacing: 6) {
                ForEach($cx.citations) { $c in
                    CitationChip(citation: $c, onRemove: { cx.citations.removeAll { $0.id == c.id } },
                                 onSaveAndSend: { cx.sendNow() })
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 4)
        }
    }
}

private struct CitationChip: View {
    @Environment(\.colorScheme) private var scheme
    @Binding var citation: ComposerCitation
    let onRemove: () -> Void
    let onSaveAndSend: () -> Void
    @State private var editing = false
    @State private var showText = false

    var body: some View {
        HStack(spacing: 4) {
            Button { showText.toggle() } label: {
                HStack(spacing: 4) {
                    Image(systemName: "quote.opening").font(.system(size: 10, weight: .semibold))
                    Text(citation.label).lineLimit(1).truncationMode(.tail).frame(maxWidth: 200, alignment: .leading)
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("View cited assistant text: \(citation.label)")
            .popover(isPresented: $showText, arrowEdge: .top) {
                ScrollView { Text(citation.text).textSelection(.enabled).padding(12).frame(maxWidth: 360, alignment: .leading) }
                    .frame(maxHeight: 240)
            }
            Button { editing = true } label: {
                Image(systemName: citation.comment.isEmpty ? "text.bubble" : "text.bubble.fill").font(.system(size: 11))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(citation.comment.isEmpty ? "Add comment to citation" : "Edit citation comment")
            .help(citation.comment.isEmpty ? "Add comment to citation" : "Edit citation comment")
            .popover(isPresented: $editing, arrowEdge: .top) {
                CitationCommentEditor(initial: citation.comment,
                                      onSave: { citation.comment = $0; editing = false },
                                      onSaveAndSend: { citation.comment = $0; editing = false; onSaveAndSend() },
                                      onCancel: { editing = false })
            }
            Button(action: onRemove) { T3Icon(name: .x, size: 10, color: T3.fgMuted(scheme)) }
                .buttonStyle(.plain)
                .accessibilityLabel("Remove citation")
        }
        .font(.system(size: 12))
        .foregroundStyle(T3.fg(scheme))
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 7).fill(T3.cardBg(scheme)))
        .overlay(RoundedRectangle(cornerRadius: 7).stroke(T3.cardBorder(scheme), lineWidth: 1))
    }
}

/// Éditeur T3 du commentaire de citation : Entrée enregistre, ⌘Entrée enregistre et envoie,
/// ⇧Entrée insère une ligne ; Cancel, Save ("Shorten comment" au-delà de la limite).
struct CitationCommentEditor: View {
    @Environment(\.colorScheme) private var scheme
    @State private var draft: String
    let onSave: (String) -> Void
    let onSaveAndSend: (String) -> Void
    let onCancel: () -> Void
    @FocusState private var focused: Bool

    init(initial: String, onSave: @escaping (String) -> Void, onSaveAndSend: @escaping (String) -> Void, onCancel: @escaping () -> Void) {
        _draft = State(initialValue: initial)
        self.onSave = onSave
        self.onSaveAndSend = onSaveAndSend
        self.onCancel = onCancel
    }

    private var tooLong: Bool { draft.count > ComposerCitation.maxComment }
    private var value: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .topLeading) {
                if draft.isEmpty {
                    Text("Add an optional comment...").foregroundStyle(T3.fgMuted(scheme)).padding(.top, 1).padding(.leading, 5)
                }
                TextEditor(text: $draft)
                    .scrollContentBackground(.hidden)
                    .focused($focused)
                    .accessibilityLabel("Comment on selected text")
                    .help("Enter to save the citation comment; Command/Ctrl+Enter to save and send; Shift+Enter for a new line.")
                    .onKeyPress(.return, phases: .down) { press in
                        if press.modifiers.contains(.shift) { return .ignored }
                        guard !tooLong else { return .handled }
                        if press.modifiers.contains(.command) { onSaveAndSend(value) } else { onSave(value) }
                        return .handled
                    }
            }
            .font(.system(size: 13))
            .frame(width: 320, height: 84)
            if tooLong {
                Text("Comments can contain up to \(ComposerCitation.maxComment) characters.")
                    .font(.system(size: 11)).foregroundStyle(T3.removed)
            }
            HStack {
                Spacer()
                Button("Cancel", action: onCancel).keyboardShortcut(.cancelAction)
                Button(tooLong ? "Shorten comment" : "Save") { onSave(value) }
                    .disabled(tooLong)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(12)
        .onAppear { focused = true }
    }
}

// MARK: - Actions des liens de fichier et des médias (T3 MarkdownFileLink, MediaActions)

/// Exécute les commandes publiées par FondationKit (`FileLinkCommands.post`) : menu d'un lien de
/// fichier dans une réponse et menu d'une image. Les commandes qui agissent sur la machine
/// (Reveal in Finder, Download, Save image) passent par les API système habituelles.
@MainActor enum FileLinkCommandHandler {
    static func handle(_ note: Notification, store: FondationStoreViewModel,
                       openFile: @escaping (String) -> Void, openDiff: @escaping () -> Void,
                       openBrowser: @escaping () -> Void) {
        guard let info = note.object as? [String: String], let raw = info["command"],
              let cmd = FileLinkCommand(rawValue: raw), let path = info["path"] else { return }
        let root = store.activeProject?.rootPath ?? ""
        let url = URL(string: path)
        let full: String = {
            if let url, url.isFileURL { return url.path(percentEncoded: false) }
            if path.hasPrefix("/") || root.isEmpty { return path }
            return (root as NSString).appendingPathComponent(path)
        }()
        let relative = !root.isEmpty && full.hasPrefix(root + "/") ? String(full.dropFirst(root.count + 1)) : full
        let pb = NSPasteboard.general
        // T3 MarkdownFileLink / ChatMarkdown : chaque échec donne un toast titré par l'action.
        let remote = url?.scheme?.hasPrefix("http") == true
        let exists = remote || FileManager.default.fileExists(atPath: full)
        let machine = Host.current().localizedName ?? "this Mac"
        let notFound = "The file was not found on \(machine) at \(full)."
        switch cmd {
        case .open, .openInFileViewer:
            guard exists else { ToastCenter.shared.show(.error, "Unable to open file", description: notFound); return }
            openFile(full)
        case .openDiff: openDiff()
        case .openInBrowser:
            guard exists else { ToastCenter.shared.show(.error, "Unable to open in browser", description: notFound); return }
            NotificationCenter.default.post(name: .fondationOpenInPreviewBrowser, object: URL(fileURLWithPath: full))
            openBrowser()
        case .previewMedia:
            guard exists else { ToastCenter.shared.show(.error, "Media unavailable", description: notFound); return }
            NotificationCenter.default.post(name: .fondationPreviewMedia, object: URL(fileURLWithPath: full).absoluteString)
        case .reveal:
            guard exists else { ToastCenter.shared.show(.error, "Unable to reveal file", description: notFound); return }
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: full)])
        case .download, .saveMedia: save(from: url?.scheme?.hasPrefix("http") == true ? url! : URL(fileURLWithPath: full))
        case .copyRelativePath:
            pb.clearContents()
            if !pb.setString(relative, forType: .string) { ToastCenter.shared.show(.error, "Failed to copy relative path") }
        case .copyFullPath:
            pb.clearContents()
            if !pb.setString(full, forType: .string) { ToastCenter.shared.show(.error, "Failed to copy full path") }
        case .copyURL: pb.clearContents(); pb.setString(path, forType: .string)
        case .copyImage:
            Task {
                let src = url?.scheme?.hasPrefix("http") == true ? url! : URL(fileURLWithPath: full)
                guard let data = try? await data(from: src), let img = NSImage(data: data) else {
                    ToastCenter.shared.show(.error, "Could not copy image"); return
                }
                pb.clearContents(); pb.writeObjects([img])
            }
        case .addToChat:
            NotificationCenter.default.post(name: .fondationAttachFileToChat, object: URL(fileURLWithPath: full))
        }
    }

    private static func data(from url: URL) async throws -> Data {
        if url.isFileURL { return try Data(contentsOf: url) }
        return try await URLSession.shared.data(from: url).0
    }

    private static func save(from src: URL) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = src.lastPathComponent.isEmpty ? "download" : src.lastPathComponent
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        Task {
            do {
                let d = try await data(from: src)
                try d.write(to: dest)
            } catch {
                ToastCenter.shared.show(.error, "Could not download file", description: error.localizedDescription)
            }
        }
    }
}

extension Notification.Name {
    /// Objet : URL d'un fichier à joindre au composer visible ("Add to chat" de l'aperçu d'image).
    static let fondationAttachFileToChat = Notification.Name("fondation.composer.attachFile")
}
