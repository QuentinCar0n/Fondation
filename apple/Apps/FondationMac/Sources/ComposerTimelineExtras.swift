import AppKit
import FondationKit
import SwiftUI
import UniformTypeIdentifiers

// Compléments du composer et de la timeline, branchés par de petites lignes dans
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
    var expanded: Bool { get { short.isOpen } set { short.isOpen = newValue } }
    var short = ShortComposer()
    /// Calque "Drop files to attach" visible.
    var dropTargeted = false
    /// Envoi retenu : texte qui attend ses fichiers en cours d'envoi, ou l'hôte (FondationKit, testé).
    let held = HeldSend(text: debugEnv["FONDATION_HELD_SEND"] == "1" ? debugEnv["FONDATION_COMPOSER_TEXT"] ?? "" : nil)
    var heldText: String? { held.text }
    /// Touches tenues au Return d'un message qui part plus tard : il part comme demandé (file ou réorientation).
    @ObservationIgnored private(set) var heldFlags: NSEvent.ModifierFlags?
    /// Navigation demandée avec l'envoi (⌘↵, ⌘⌥↵) : elle suit le message retenu.
    @ObservationIgnored private var afterHeld: (() -> Void)?
    /// Suite du message retenu quand son chat quitte l'écran, avec les touches de son Return (#25).
    @ObservationIgnored private var whenLeft: (@MainActor (NSEvent.ModifierFlags?) -> Void)?
    /// Drafts whose message goes on without the composer: their files leave with it (#25).
    @ObservationIgnored var goingOn: Set<String> = []
    /// Bascule de compaction : `true` = "Keep" (garder tout l'historique).
    var keepFullHistory = false
    /// Bannières fermées (identifiants).
    var dismissed: Set<String> = []
    /// "Suggest next prompt" : suggestion du thread affiché, et runs dont la suggestion a été écartée.
    var suggestion: PromptSuggestion?
    var suggestionThread: String?
    var dismissedSuggestionRuns: Set<String> = []
    /// Préférence `promptSuggestionsEnabled` (activée par défaut dans Fondation : prédiction locale gratuite).
    @ObservationIgnored var suggestionsEnabled: Bool {
        UserDefaults.standard.object(forKey: Pref.suggestNextPrompt) as? Bool ?? Pref.suggestNextPromptDefault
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

    /// `/clear` : threads dont le prochain message démarre une session neuve (bannière
    /// "Your next message starts a fresh session", annulable par "Keep the current session").
    var freshSessionThreads: Set<String> = debugEnv["FONDATION_FRESH_SESSION"].map { Set([$0]) } ?? []
    /// "Reply to this response" : citation en bandeau "Replying to", annulable ("Cancel reply").
    var replyQuote: String?
    /// Texte sélectionné dans la timeline (barre "Cite" / "Ask in side chat").
    var selection: String?
    /// Citations posées par "Cite" (puces au-dessus du composer, commentaire facultatif).
    var citations: [ComposerCitation] = debugEnv["FONDATION_CITATION"].map { [ComposerCitation(text: $0)] } ?? []
    /// "Choose models" : modèles choisis par ⇧-clic dans le sélecteur (brouillon seulement).
    /// Deux ou plus : un thread par modèle, chacun dans son worktree.
    var multiModels: [String] = debugEnv["FONDATION_MULTI_MODELS"].map { $0.split(separator: ",").map(String.init) } ?? []
    @ObservationIgnored private var mouseMonitor: Any?
    @ObservationIgnored private var ignoreSelectionUntil = Date.distantPast

    /// Brouillon de triage.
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

    /// Quotes of the chats not on screen: a quote goes out with the next message of its own chat (#16).
    @ObservationIgnored private var parkedQuotes: [String: (reply: String?, citations: [ComposerCitation])] = [:]
    @ObservationIgnored private var quotesKey: String?

    /// Another chat is on screen. Called by each composer of the window: the second call changes nothing.
    func showQuotes(of key: String, leaving old: String) {
        guard quotesKey ?? old != key else { return }
        parkedQuotes[quotesKey ?? old] = (replyQuote, citations)
        quotesKey = key
        (replyQuote, citations) = parkedQuotes.removeValue(forKey: key) ?? (nil, [])
    }

    /// The quotes of a chat left before its message went out, in front of `text`.
    func applyParkedQuotes(of key: String, to text: String) -> String {
        guard let parked = parkedQuotes.removeValue(forKey: key) else { return text }
        let shown = (replyQuote, citations, triage)
        (replyQuote, citations, triage) = (parked.reply, parked.citations, false)
        defer { (replyQuote, citations, triage) = shown }
        return applyReply(text)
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

    /// Bloc cité Markdown, comme la citation.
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

    /// À appeler en tête de `submitPrompt`. Retient l'envoi tant que `waits` le demande : l'hôte pour ce que la
    /// file d'envoi ne porte pas (#16), ses fichiers pour un message (#25). Le texte reste dans le composer, puis
    /// `resume` est rappelé et dit si le message est parti. `left` : le chat a quitté l'écran avant.
    /// Renvoie `true` si l'envoi est retenu.
    func interceptSend(text: String, waits: @escaping @MainActor () -> Bool, resume: @escaping @MainActor () -> Bool,
                       left: @escaping @MainActor (NSEvent.ModifierFlags?) -> Void) -> Bool {
        let kept = heldText == nil ? heldFlags : nil // envoyé pendant une dictée : ses touches d'alors
        let holds = held.hold(text, while: waits, then: { [weak self] in
            guard let self else { return }
            let next = self.afterHeld
            (self.afterHeld, self.whenLeft) = (nil, nil)
            if resume() { next?() }
            self.heldFlags = nil
        })
        if holds { // le dernier Return décide des touches et de la navigation
            keepKeys()
            if let kept { heldFlags = kept }
            (afterHeld, whenLeft) = (nil, left)
        }
        return holds
    }

    /// Le message partira plus tard : il part avec les touches de son Return, `keys` au retour dans un chat quitté.
    func keepKeys(_ keys: NSEvent.ModifierFlags? = nil) { heldFlags = keys ?? NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags }

    func releaseKeys() { if heldText == nil { heldFlags = nil } }

    func cancelHeld() {
        held.cancel()
        heldFlags = nil
        (afterHeld, whenLeft) = (nil, nil)
    }

    /// Un autre chat est à l'écran : ce composer n'attend plus, `left` décide de la suite.
    func leaveHeld() {
        let (left, keys) = (whenLeft, heldFlags)
        cancelHeld()
        left?(keys)
    }

    /// Ce que l'envoi retenu attend : ses fichiers, sinon l'hôte.
    func heldTitle(_ store: FondationStoreViewModel) -> String {
        let left = AttachmentUploads.shared.queue.waiting(for: store.composerDraftKey).filter { $0.ref == nil }.count
        guard left > 0 else { return "Sending message" }
        return left == 1 ? "Waiting for 1 upload" : "Waiting for \(left) uploads"
    }

    // ── Compaction ──

    /// Nombre de tokens à compacter avant le prochain envoi, ou `nil` si n'afficherait pas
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
        // `/clear` : la session native est oubliée juste avant le message suivant.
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

    /// Libellé accessible du bouton d'envoi.
    func sendLabel(store: FondationStoreViewModel, editingQueued: Bool, followUp: String) -> String {
        let working = store.selectedThread?.runState.isWorking == true
        if heldText != nil { return "Sending when ready" }
        if isPaused(store) && !editingQueued { return "Resume chat" }
        if editingQueued { return "Update queued message" }
        if compactsBeforeSend(store) { return "Compact and send" }
        if working { return followUp == "queue" ? "Queue message" : followUp == "steer" ? "Steer message" : "Send follow-up" }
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
        let working = store.selectedThread?.runState.isWorking == true
        if !canSend {
            // "Resume thread" : relance un thread en pause même sans texte.
            guard isPaused(store) else { return }
            setText("Continue")
        }
        let current = store.selectedThreadId
        submit()
        let next: () -> Void = { [weak self] in
            guard let self else { return }
            self.navigate(store: store, from: current, working: working, cmd: cmd, opt: opt, sendShortcut: sendShortcut)
        }
        if heldText == nil { next() } else { afterHeld = next }
    }

    /// Après l'envoi : ⌘↵ et ⌘⌥↵ changent de vue. `current` : le thread du message, nil pour un brouillon.
    private func navigate(store: FondationStoreViewModel, from current: String?, working: Bool, cmd: Bool, opt: Bool, sendShortcut: String) {
        if current == nil {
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

    /// Format (`wS`) : 950, 12.3k, 45k, 1.2m.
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
    /// Composer étroit : les contrôles passent dans "More composer controls".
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
    /// A take is in progress, in this chat or in another one.
    var dictating = false
    var onDictate: () -> Void = {}
    @ViewBuilder let content: () -> Content
    @UIModeSetting private var uiMode

    /// "Not sent" and its Retry are in the full field: a chat that holds such a message keeps it (#16).
    private var holdsUnsent: Bool { store.selectedThreadId.map { MessageOutbox.shared.holdsUnsent($0) } ?? false }

    /// `max-sm` : 640 pt.
    private var collapsed: Bool {
        // A usage limit sits at the top of the full field: a paused chat keeps it.
        cx.short.isShort(width: width, draft: prompt, keepsField: cx.isPaused(store) || holdsUnsent || cx.heldText != nil, dictating: dictating)
    }

    var body: some View {
        VStack(spacing: 8) {
            // Citations and side chat are advanced (PLAN 2.3): no selection bar in simple mode.
            if uiMode == .advanced, let sel = cx.selection, store.selectedThreadId != nil {
                TimelineSelectionBar(
                    selection: sel,
                    onCite: {
                        // La sélection devient une puce de citation (commentaire facultatif).
                        guard let sel = cx.consumeSelection() else { return }
                        cx.citations.append(ComposerCitation(text: sel))
                        cx.expanded = true
                    },
                    onAskSide: {
                        guard let sel = cx.consumeSelection() else { return }
                        // "/side" ouvre la discussion latérale à l'envoi, avec la citation.
                        prompt = "/side " + ComposerExtras.quoted(sel) + "\n\n" + prompt // what was typed stays (#16)
                        cx.expanded = true
                    })
            }
            if let voice = VoiceController.active, voice.currentText != nil, store.selectedThreadId != nil {
                ReadAloudBar(voice: voice)
            }
            ComposerBannerStack(cx: cx, store: store)
            if let tid = store.selectedThreadId, !newThread, ReadOnlyComposerBar.state(store) == nil {
                // The failure row owns Retry; the pill shows only while it is scrolled out of view (issue #6).
                ThreadStatusStrip(store: store, threadId: tid, awayFromEnd: MacTimelineScroll.shared.away[tid] ?? false)
            } // [THR-1]
            ComposerCitationChips(cx: cx)
            if let ro = ReadOnlyComposerBar.state(store) {
                ReadOnlyComposerBar(label: ro.label, via: ro.via, working: ro.working)
            } else if collapsed {
                CollapsedComposerBar(prompt: prompt, placeholder: newThread ? "Ask anything..." : "Ask anything...",
                                     sendLabel: cx.compactsBeforeSend(store) ? "Open composer to compact and send" : "Submit message",
                                     onDictate: { cx.short.dictate() }) {
                    cx.expanded = true
                }
            } else {
                content().environment(\.composerCompact, width < 560)
                    .onAppear {
                        // Next turn of the loop: the take looks for its field in the window (#20).
                        if cx.short.takeDictation() { DispatchQueue.main.async(execute: onDictate) }
                    }
            }
        }
        // "Preview media" d'un lien de fichier : aperçu agrandi (FondationKit ExpandedMediaView).
        .modifier(MediaPreviewHost(enabled: !newThread))
        .task(id: store.baseURL) { MacActiveDaemon.track(store) }
        // The team room's read-only bar: the room as the daemon has it, read again on each daemon
        // change and each thread opened (another device may have turned the room on).
        .task(id: "\(store.baseURL.absoluteString)|\(store.selectedThreadId ?? "")") {
            await BotRoomState.shared.refresh(store)
        }
        .onChange(of: prompt) { _, new in
            if let held = cx.heldText, new != held { cx.cancelHeld() }
        }
        .onChange(of: cx.held.shows) { _, shown in
            if shown { AccessibilityNotification.Announcement(cx.heldTitle(store)).post() }
        }
        .onKeyPress(.escape) {
            guard cx.heldText != nil else { return .ignored }
            cx.cancelHeld()
            return .handled
        }
        .onChange(of: store.selectedThreadId) { old, new in
            cx.showQuotes(of: new ?? ComposerDraftStore.newThreadKey, leaving: old ?? ComposerDraftStore.newThreadKey)
            if new != nil { cx.triage = false }
            cx.keepFullHistory = false
            cx.short.changeChat(width: width)
        }
        // "Add to chat" / "Use template" : texte ajouté au composer visible (règle O7 pour les modèles).
        .onReceive(NotificationCenter.default.publisher(for: .fondationAddToChat)) { note in
            guard let text = note.object as? String, newThread == (store.selectedThreadId == nil) else { return }
            // Un composer en lecture seule, ou dont l'envoi attend la connexion, refuse l'ajout.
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

/// Composer réduit : une ligne cliquable "Expand composer" et le bouton d'envoi.
struct CollapsedComposerBar: View {
    @Environment(\.colorScheme) private var scheme
    let prompt: String
    let placeholder: String
    /// "Open composer to compact and send" quand l'envoi compacte d'abord.
    var sendLabel = "Submit message"
    let onDictate: () -> Void
    let onExpand: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onExpand) {
                Text(prompt.trimmingCharacters(in: .whitespaces).isEmpty ? placeholder : prompt)
                    .textFont(14)
                    .foregroundStyle(prompt.isEmpty ? FStyle.fgMuted(scheme) : FStyle.fg(scheme))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Expand composer")
            .help("Expand composer")
            // E2E bench: narrow window, the field and send of the reduced composer (both expand it).
            .e2eMarker("fd.composer.field", value: prompt)
            ShortBarMicButton(action: onDictate)
            Button(action: onExpand) {
                FIcon(name: .submit, size: 14, color: FStyle.fgMuted(scheme))
                    .frame(width: 32, height: 32)
                    .background(FStyle.fg(scheme).opacity(0.12))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(sendLabel)
            .help(sendLabel)
            .accessibilityIdentifier("fd.composer.send")
        }
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .padding(.vertical, 8)
        .fondationGlass(RoundedRectangle(cornerRadius: 16, style: .continuous),
                        fallback: FStyle.newComposerBg(scheme), border: FStyle.newComposerBorder(scheme))
    }
}

// MARK: - Pile de bannières (ComposerBanner)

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
        if cx.held.shows {
            out.append(ComposerNotice(
                id: "held-composer-send", icon: "", spinning: true,
                title: cx.heldTitle(store), description: "Edit or press Esc to cancel",
                actionTitle: "Cancel", action: { cx.cancelHeld() }))
        }
        // Coupure : plus de grosse carte au-dessus du composer. La ligne fine du fil (ReconnectLine,
        // après 3 s) et la pastille de la sidebar suffisent, comme sur l'iPhone.
        if let tid = store.selectedThreadId, cx.freshSessionThreads.contains(tid) {
            out.append(ComposerNotice(
                id: "fresh-session", icon: "arrow.counterclockwise",
                title: "Your next message starts a fresh session",
                description: "The agent won't see earlier messages in this chat.",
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
        case .info: FStyle.fgMuted(scheme)
        case .warning: FondationPalette.amber
        case .error: FStyle.removed
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 8) {
                Group {
                    if notice.spinning {
                        ProgressView().controlSize(.small).scaleEffect(0.7)
                    } else {
                        Image(systemName: notice.icon).glyphFont(13).foregroundStyle(tint)
                    }
                }
                .frame(width: 16, height: 16)
                Text(notice.title)
                    .textFont(14, weight: .medium)
                    .foregroundStyle(FStyle.fg(scheme))
                    .lineLimit(1)
                    .layoutPriority(1)
                if let d = notice.description {
                    Text(d)
                        .textFont(14)
                        .foregroundStyle(FStyle.fgMuted(scheme))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if notice.id != "reply-to" {
                    Button { showDetails.toggle() } label: {
                        Image(systemName: "info.circle")
                            .glyphFont(13)
                            .foregroundStyle(FStyle.fgMuted(scheme))
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Show details: \(notice.title)")
                    .help("Show details")
                    .popover(isPresented: $showDetails, arrowEdge: .top) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(notice.title).textFont(13, weight: .medium)
                            Text(d).textFont(13).foregroundStyle(.secondary)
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
                    .textFont(12, weight: .medium)
                    .foregroundStyle(FStyle.fg(scheme))
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .contentShape(Rectangle())
                    .background(RoundedRectangle(cornerRadius: 6).fill(FStyle.fg(scheme).opacity(0.04)))
            }
            if let dismiss = notice.onDismiss {
                Button(action: dismiss) {
                    FIcon(name: .x, size: 14, color: FStyle.fgMuted(scheme))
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
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(FStyle.newComposerBg(scheme)))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(
            notice.variant == .info ? FStyle.newComposerBorder(scheme) : tint.opacity(0.35), lineWidth: 1))
        .accessibilityElement(children: .contain)
    }
}

// MARK: - Barre lecture seule (ReadOnlyComposerBar)

struct ReadOnlyComposerBar: View {
    @Environment(\.colorScheme) private var scheme
    let label: String
    let via: String
    let working: Bool

    /// `via` of the team room: the bar then says what the room is instead of where it runs.
    static let roomVia = "bots"

    /// Thread d'une autre machine, ouvert en invité. Fondation ne sert pas encore de thread lié :
    /// la barre ne s'affiche que si `FONDATION_READONLY=<machine>` est posé.
    /// The bots' team room is read-only too: the daemon refuses a human turn there (409
    /// `room_read_only`), so the composer gives way to this bar.
    static func state(_ store: FondationStoreViewModel) -> (label: String, via: String, working: Bool)? {
        if BotRoomState.shared.room?.isRoom(threadId: store.selectedThreadId) == true {
            return ("Team room", roomVia, false)
        }
        guard let machine = debugEnv["FONDATION_READONLY"], store.selectedThreadId != nil else { return nil }
        return (machine, debugEnv["FONDATION_READONLY_VIA"] ?? "link", store.selectedThread?.runState.isWorking == true)
    }

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 8) {
                FIcon(name: .lock, size: 16, color: FStyle.fgMuted(scheme))
                Text("Read-only").textFont(14, weight: .medium).foregroundStyle(FStyle.fg(scheme))
            }
            Text(detail)
                .textFont(14)
                .foregroundStyle(FStyle.fgMuted(scheme))
                .lineLimit(via == Self.roomVia ? 2 : 1)
                .fixedSize(horizontal: false, vertical: via == Self.roomVia)
            Spacer(minLength: 0)
        }
        .padding(.leading, 20)
        .padding(.trailing, 8)
        .padding(.vertical, 8)
        .frame(minHeight: 48)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(FStyle.newComposerBg(scheme)))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(FStyle.newComposerBorder(scheme), lineWidth: 1))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Read-only")
        .accessibilityValue(detail)
    }

    private var detail: String {
        if via == Self.roomVia { return BotRoom.readOnlyBarText }
        return working ? "On \(label) via \(via) · Working" : "On \(label) via \(via)"
    }
}

// MARK: - More composer controls

/// Débordement de la disposition compacte : le menu des permissions.
struct MoreComposerControlsButton: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.composerCompact) private var compact
    @Binding var permission: PermissionMode
    @State private var open = false

    // Simple mode (PLAN 2.3): its only content, the permission mode, is advanced.
    var body: some View { advancedBody.advancedOnly() }

    @ViewBuilder private var advancedBody: some View {
        if compact {
            Button { open.toggle() } label: {
                FIcon(name: .more, size: 16, color: FStyle.fgMuted(scheme))
                    .frame(width: 28, height: 28)
                    .background(open ? FStyle.fg(scheme).opacity(0.06) : .clear)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("More composer controls")
            .e2eMarker("fd.composer.mode", value: permission.rawValue)
            .help("More composer controls")
            .fPopover(isPresented: $open, id: "moreComposerControls", placement: .aboveLeading) {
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
    /// Files uploaded, with the key of the draft they were added to.
    let onAttached: DraftUploadQueue.Join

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
                let draft = store.composerDraftKey
                Task { await attach([url], to: draft) }
            }
    }

    /// Coller des images ou des fichiers dans le composer les joint. Renvoie `false` s'il n'y a
    /// que du texte (le collage normal du champ s'applique alors).
    @MainActor private func paste(from pb: NSPasteboard) -> Bool {
        let draft = store.composerDraftKey
        let urls = (pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        if !urls.isEmpty {
            Task { await attach(urls, to: draft) }
            return true
        }
        if let text = pb.string(forType: .string), LargePaste.shouldAttach(text) {
            let name = LargePaste.nextName(taken: Set(attachments.map(\.filename)))
            guard let url = MacAttachmentIntake.temporaryFile(data: Data(text.utf8), name: name) else { return false }
            Task { await attach([url], to: draft) }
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
                Task { await attach([url], to: draft) }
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
        let draft = store.composerDraftKey
        var accepted = false
        for p in providers {
            if p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                accepted = true
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    Task { @MainActor in await attach([url], to: draft) }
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

    @MainActor private func attach(_ urls: [URL], to draft: String) async {
        var files: [URL] = []
        for url in urls {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                insertText("@" + url.path)
            } else {
                files.append(url)
            }
        }
        // Progression, limites et Retry dans la rangée de puces (AttachmentUploads, MacAttachmentTray.swift).
        await AttachmentUploads.shared.upload(files, to: draft, store: store, join: onAttached)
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
                .fill(FStyle.accentAuto.opacity(0.035))
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(FStyle.accentAuto.opacity(0.6), style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
            HStack(spacing: 8) {
                FIcon(name: .attach, size: 16, color: FStyle.accentAuto)
                Text("Drop files to attach")
                    .textFont(14, weight: .medium)
                    .foregroundStyle(FStyle.fg(scheme))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(Capsule().fill(FStyle.canvas(scheme).opacity(0.95)))
            .overlay(Capsule().strokeBorder(FStyle.accentAuto.opacity(0.25), lineWidth: 1))
            .shadow(color: .black.opacity(0.25), radius: 10, y: 4)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.updatesFrequently)
        }
        .padding(8)
        .allowsHitTesting(false)
    }
}

// MARK: - Timeline : "Scroll to end" et bannière fournisseur

/// Whether each thread's timeline is scrolled away from its end, for the status pill above the
/// composer (issue #6): the same "far from the end" that shows "Scroll to end".
@MainActor @Observable
final class MacTimelineScroll {
    static let shared = MacTimelineScroll()
    var away: [String: Bool] = [:]
}

struct TimelineExtras: ViewModifier {
    let proxy: ScrollViewProxy
    let store: FondationStoreViewModel
    /// Hauteur du composer flottant posé sur le bas du fil : le bouton "Scroll to end" se pose au-dessus.
    var bottomInset: CGFloat = 0
    /// AppKit timeline (TimelineAppKit.swift): its jumps and its "far from the end" state; nil for the
    /// SwiftUI timeline, driven by `proxy`.
    var controller: MacTimelineController? = nil
    @State private var atBottom = true

    private var showsScrollToEnd: Bool { controller.map { $0.farFromEnd } ?? !atBottom }

    private func jump(to id: String, anchor: UnitPoint, animated: Bool) {
        if let controller {
            controller.scroll(to: id, anchor: anchor == .top ? .top : .center, animated: animated)
        } else {
            TimelineTailWindow.shared.scroll(proxy, to: id, anchor: anchor, threadId: store.currentPage?.thread.id,
                                             animation: animated ? .default : nil)
        }
    }

    func body(content: Content) -> some View {
        content
            .environment(\.timelineContext, TimelineContext(page: store.currentPage))
            // "Run in terminal" des blocs shell : terminal intégré du thread (agit sur la machine :
            // jamais pressé par le robot).
            .environment(\.markdownRunInTerminal, { cmd in TerminalRunQueue.run(cmd) })
            // Plan actions ▸ "Save to workspace" : écrit le plan dans le projet du thread.
            .environment(\.planSaveToWorkspace, { path, content in
                guard let pid = store.currentPage?.thread.projectId else { return }
                Task { await PlanWorkspaceSave.save(store: store, projectId: pid, path: path, content: content) }
            })
            .onScrollGeometryChange(for: Bool.self) { g in
                TimelineFollowRule.isAtEnd(offset: g.contentOffset.y, height: g.contentSize.height,
                                           insets: g.contentInsets.top + g.contentInsets.bottom,
                                           container: g.containerSize.height)
            } action: { _, v in
                atBottom = v
            }
            .onChange(of: "\(store.currentPage?.thread.id ?? "")|\(showsScrollToEnd)", initial: true) {
                guard let tid = store.currentPage?.thread.id else { return }
                MacTimelineScroll.shared.away[tid] = showsScrollToEnd
            }
            .overlay(alignment: .bottom) {
                if showsScrollToEnd {
                    ScrollToEndButton {
                        if let controller { controller.scrollToEnd(animated: true) } else {
                            withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("bottom", anchor: .bottom) }
                        }
                    }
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
                jump(to: item.id, anchor: .center, animated: true)
            }
            .task(id: store.baseURL) { MacActiveDaemon.track(store) }
            .task(id: store.currentPage?.thread.id) {
                // Capture : remonte en haut du fil pour montrer "Scroll to end".
                guard debugEnv["FONDATION_SCROLL_TOP"] == "1", let first = store.currentPage?.items.first?.id else { return }
                try? await Task.sleep(for: .milliseconds(900))
                jump(to: first, anchor: .top, animated: false)
            }
    }
}

struct ScrollToEndButton: View {
    @Environment(\.colorScheme) private var scheme
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "arrow.down").glyphFont(11, weight: .medium)
                Text("Scroll to end").textFont(12, weight: .medium)
            }
            .foregroundStyle(FStyle.fg(scheme))
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(FStyle.fg(scheme).opacity(0.1), lineWidth: 1))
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
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(FStyle.fg(scheme).opacity(0.1), lineWidth: 0.5))
            .shadow(color: .black.opacity(scheme == .dark ? 0.45 : 0.16), radius: 18, y: 8)
            .shadow(color: .black.opacity(0.08), radius: 2, y: 1)
            .padding(.trailing, 16)
    }

    private func closeButton(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            FIcon(name: .x, size: 11, color: FStyle.fgMuted(scheme)).frame(width: 20, height: 20).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Dismiss")
        .accessibilityLabel(label)
    }

    /// Carte "provider ready" après une installation ou une connexion réussie.
    private func readyCard(_ p: ProviderInstanceStatus) -> some View {
        card {
            HStack(alignment: .top, spacing: 12) {
                logo(p)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        Image(systemName: "checkmark.circle.fill").glyphFont(12).foregroundStyle(FStyle.done)
                        Text("\(p.label) is ready").textFont(13.5, weight: .semibold).foregroundStyle(FStyle.fg(scheme))
                    }
                    Text(p.version.map { "Version \($0). New messages use it." } ?? "New messages use it.")
                        .textFont(12.5).foregroundStyle(FStyle.fgMuted(scheme))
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
                            .textFont(13.5, weight: .semibold)
                            .foregroundStyle(FStyle.fg(scheme))
                            .fixedSize(horizontal: false, vertical: true)
                        Text(installed ? "It stopped answering its status check. Open its settings to see why."
                                       : "Install it and sign in. It takes about a minute.")
                            .textFont(12.5).foregroundStyle(FStyle.fgMuted(scheme))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 8) {
                        Button(installed ? "Open provider setup" : "Set up \(p.label)") { ComposerCommands.post("settings") }
                            .buttonStyle(.plain)
                            .textFont(12, weight: .semibold)
                            .foregroundStyle(OnbColor.onAccent(scheme))
                            .padding(.horizontal, 10).frame(height: 26)
                            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(OnbColor.accent(scheme)))
                        if installed {
                            Button {
                                refreshing = true
                                Task { await store.refreshProviders(); refreshing = false }
                            } label: {
                                HStack(spacing: 4) {
                                    FIcon(name: .refresh, size: 11, color: FStyle.fgMuted(scheme))
                                    Text(refreshing ? "Refreshing…" : "Refresh")
                                }
                                .textFont(12, weight: .medium)
                                .foregroundStyle(FStyle.fg(scheme))
                                .padding(.horizontal, 10).frame(height: 26)
                                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(FStyle.fg(scheme).opacity(0.07)))
                            }
                            .buttonStyle(.plain)
                            .disabled(refreshing)
                            .accessibilityLabel("Refresh \(p.label) provider status")
                        }
                        Button("Not now") { dismiss(p) }
                            .buttonStyle(.plain)
                            .textFont(12, weight: .medium)
                            .foregroundStyle(FStyle.fgMuted(scheme))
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

/// Barre de sélection (ReadOnlyThreadTimeline) : "Cite", "Ask in side chat", "Read from here".
struct TimelineSelectionBar: View {
    @Environment(\.colorScheme) private var scheme
    let selection: String
    let onCite: () -> Void
    let onAskSide: () -> Void

    /// Au-delà d'une certaine longueur, "Shorten selection" remplace "Cite".
    private var tooLong: Bool { selection.count > 4000 }

    var body: some View {
        HStack(spacing: 2) {
            item(tooLong ? "Shorten selection" : "Cite", "quote.opening", onCite)
                .disabled(tooLong)
                .help(tooLong ? "Selection is too long to cite" : "Cite selection in composer")
            item("Ask in side chat", "bubble.left.and.text.bubble.right", onAskSide)
            item("Read from here", "speaker.wave.2") { VoiceController.active?.speak(selection) }
        }
        .padding(3)
        .background(RoundedRectangle(cornerRadius: 10).fill(FStyle.cardBg(scheme)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(FStyle.cardBorder(scheme), lineWidth: 1))
        .shadow(color: .black.opacity(0.18), radius: 8, y: 2)
        // Role="toolbar", aria-label "Selection actions".
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Selection actions")
        .frame(maxWidth: .infinity, alignment: .center)
    }

    private func item(_ title: String, _ icon: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .textFont(12.5, weight: .medium)
                .padding(.horizontal, 9).padding(.vertical, 5)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(FStyle.fg(scheme))
        .accessibilityLabel(title)
    }
}

/// Actions au survol d'une ligne de thread groupée par projet.
struct GroupedRowHoverActions<Choices: View>: View {
    @Environment(\.colorScheme) private var scheme
    @ViewBuilder let snooze: () -> Choices
    let settle: () -> Void

    var body: some View {
        HStack(spacing: 2) {
            Menu { snooze() } label: {
                Image(systemName: "clock").glyphFont(11).foregroundStyle(FStyle.textMuted(scheme))
                    .frame(width: 22, height: 18).contentShape(Rectangle())
                    .accessibilityLabel("Snooze chat")
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .help("Snooze chat")
            .accessibilityLabel("Snooze chat")
            Button(action: settle) {
                Image(systemName: "checkmark.circle").glyphFont(11).foregroundStyle(FStyle.textMuted(scheme))
                    .frame(width: 22, height: 18).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Settle chat")
            .accessibilityLabel("Settle chat")
        }
    }
}

/// "Choose models" : libellé du sélecteur en sélection multiple.
enum MultiModelLabel {
    static func text(_ ids: [String], models: [ModelOption]) -> String {
        let names = ids.map { id in models.first(where: { $0.id == id })?.shortLabel ?? id }
        if names.isEmpty { return "Choose models" }
        if names.count > 2 { return "\(names.prefix(2).joined(separator: ", ")), \(names.count - 2) more" }
        return names.joined(separator: ", ")
    }
}

/// Envoi "Choose models" : un thread par modèle (worktree dédié), même message, même titre.
@MainActor enum MultiModelSend {
    static func run(store: FondationStoreViewModel, cx: ComposerExtras, projectId: String, title: String, from draft: String,
                    fallbackProvider: String, message: (ComposerSendTarget.Target) -> OutboxMessage) -> Bool {
        let ids = cx.multiModels
        cx.multiModels = []
        var sent = false // none left: the message stays in the composer (#16)
        let models = ModelOption.merged(with: store.providers)
        for id in ids {
            let name = models.first(where: { $0.id == id })?.shortLabel ?? id
            // Un modèle dont le fournisseur n'est pas prêt ne part pas.
            let owners = store.providers.filter { $0.models.contains(where: { $0.id == id }) }
            if !owners.isEmpty, !owners.contains(where: \.available) {
                ToastCenter.shared.show(.error, "Provider for \(name) is unavailable.")
                continue
            }
            let provider = owners.first(where: \.available)?.instanceId ?? fallbackProvider
            var m = message(.init(provider: provider, model: id))
            m.create = .init(projectId: projectId, title: title.isEmpty ? name : "\(title) (\(name))", provider: provider, model: id, useWorktree: true)
            MacMessageSend.send(m, store: store, from: draft, select: id == ids.last)
            sent = true
        }
        return sent
    }
}

// MARK: - "Use suggested prompt" (Tab)

/// Texte fantôme dans le composer vide + puce "⇥ Tab" ("Use suggested prompt") ; Tab l'insère.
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
                            .textFont(ReadingMetrics.macMessage)
                            .foregroundStyle(FStyle.fgMuted(scheme))
                            .lineLimit(1)
                        Button { text = s } label: {
                            Text("⇥ Tab")
                                .textFont(11, weight: .medium)
                                .foregroundStyle(FStyle.fgMuted(scheme))
                                .padding(.horizontal, 5)
                                .frame(height: 18)
                                .overlay(RoundedRectangle(cornerRadius: 4).stroke(FStyle.fg(scheme).opacity(0.12), lineWidth: 1))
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

/// Grand collage de texte : au-delà de 32 768 caractères ou octets, le texte est joint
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
            // ⌘⇧V : coller le texte en ligne, même long.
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
            // Un texte de 32 768 caractères ou octets et plus devient une pièce jointe (⌘⇧V le garde en ligne).
            let largeText = pb.string(forType: .string).map(LargePaste.shouldAttach) ?? false
            guard hasFiles || hasImage || largeText else { return e }
            return handler(pb) ? nil : e
        }
    }
}

/// Titre "What went wrong?", machine (infobulle sur ce que fait l'agent) et
/// commande à copier pour un terminal.
struct TriageDraftHero: View {
    @Environment(\.colorScheme) private var scheme
    @State private var copied = false
    static let command = "fondationd doctor"

    var body: some View {
        VStack(spacing: 8) {
            Text("What went wrong?")
                .textFont(30)
                .kerning(-0.75)
                .foregroundStyle(FStyle.fg(scheme))
                .frame(height: 36)
                .accessibilityAddTraits(.isHeader)
            HStack(spacing: 6) {
                Text(Host.current().localizedName ?? "This machine")
                    .fontWeight(.medium)
                    .foregroundStyle(FStyle.fg(scheme))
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
                            Text(Self.command).textFont(12, design: .monospaced)
                        }
                    }
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Copy command, for a terminal")
                .accessibilityLabel("Copy command, for a terminal")
            }
            .textFont(14)
            .frame(height: 24)
        }
        .padding(.bottom, 16)
    }
}

/// Nom du projet dans "What should we build in <project>?" ouvre le sélecteur de projet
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
                .underline(true, color: FStyle.fg(scheme).opacity(hover || open ? 0.7 : 0.3))
        }
            .buttonStyle(.plain)
            .fixedSize()
            .onHover { hover = $0 }
            .help("Choose a project")
            .accessibilityLabel("Project: \(project.name)")
            .fPopover(isPresented: $open, id: "draft-project-picker", placement: .belowLeading, gap: 6, dx: -12) {
                ProjectPickerPanel(projects: projects, currentId: project.id, noProjectShortcut: shortcut,
                                   onPick: { id in open = false; onPick(id) },
                                   onNoProject: { open = false; onStartWithout() },
                                   onAdd: { open = false; onAdd() },
                                   onClose: { open = false })
            }
    }
}

// MARK: - Bouton d'arrêt du composer

extension View {
    /// Libellés du bouton carré rouge affiché pendant un tour quand le champ est vide.
    func stopGenerationButtonStyle(stopping: Bool) -> some View {
        self.disabled(stopping)
            .opacity(stopping ? 0.6 : 1)
            .help(stopping ? "Stopping…" : "Interrupt")
            .accessibilityLabel(stopping ? "Stopping" : "Stop generation")
    }
}

// MARK: - Add to another machine

/// AddProjectToMachineDialog ("Add to another machine" du menu Run on) : clone le projet sur une
/// autre machine liée et y recopie les fichiers locaux que git ne suit pas.
/// Libellés repris du bundle : "Clone <projet> and bring the local files git does not track.",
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
                    if let error { Text(error).textFont(13).foregroundStyle(FStyle.removed) }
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
                .fPopoverChrome(radius: 12)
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
            Text("Add to another machine").textFont(16, weight: .semibold).foregroundStyle(FStyle.textStrong(scheme))
            (Text("Clone ") + Text(project.name).fontWeight(.semibold) + Text(" and bring the local files git does not track."))
                .textFont(13).foregroundStyle(FStyle.fgMuted(scheme))
        }
    }

    private var flow: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Label(sourceLabel.isEmpty ? "This machine" : sourceLabel, systemImage: "laptopcomputer")
                    .textFont(13, weight: .medium).lineLimit(1)
                Text(project.rootPath).textFont(11, design: .monospaced).foregroundStyle(FStyle.fgMuted(scheme))
                    .lineLimit(1).truncationMode(.head)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(spacing: 2) {
                Text("git clone")
                Image(systemName: "arrow.right")
                Text(picked.isEmpty ? "no files" : (picked.count == 1 ? "+ 1 file" : "+ \(picked.count) files"))
            }
            .textFont(11).foregroundStyle(FStyle.fgMuted(scheme)).frame(width: 96)
            VStack(alignment: .leading, spacing: 4) {
                if machines.count > 1 {
                    Picker("Machine to add the project to", selection: Binding(get: { target?.environmentId }, set: { targetId = $0; error = nil })) {
                        ForEach(machines) { m in Text(m.name).tag(Optional(m.environmentId)) }.controlText()
                    }
                    .labelsHidden().controlSize(.small)
                    .accessibilityLabel("Machine to add the project to")
                } else {
                    Label(target?.name ?? "No machine available", systemImage: "desktopcomputer")
                        .textFont(13, weight: .medium).lineLimit(1)
                }
                Text(destination).textFont(11, design: .monospaced).foregroundStyle(FStyle.fgMuted(scheme))
                    .lineLimit(1).truncationMode(.head)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var cloneOver: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Clone over").textFont(13, weight: .medium)
            if source?.sshUrl != nil, source?.httpsUrl != nil {
                FSegmentedPicker("Clone protocol", selection: $protocolChoice) {
                    Text("SSH").tag("ssh")
                    Text("HTTPS").tag("https")
                }
            }
            Text(cloneURL ?? (source == nil ? "…" : "No remote")).textFont(11, design: .monospaced)
                .foregroundStyle(FStyle.fgMuted(scheme)).lineLimit(1).truncationMode(.middle)
        }
    }

    private var folderField: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(target.map { "Folder on \($0.name)" } ?? "Folder on the other machine").textFont(13, weight: .medium)
            TextField("", text: Binding(get: { destination }, set: { folder = $0; error = nil }))
                .textFieldStyle(.roundedBorder).textFont(12, design: .monospaced)
                .accessibilityLabel(target.map { "Folder on \($0.name)" } ?? "Folder on the other machine")
        }
    }

    private var ignoredFiles: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("Copy ignored files").textFont(13, weight: .medium).frame(maxWidth: .infinity, alignment: .leading)
                if !allFiles.isEmpty {
                    Text("\(picked.count) of \(source?.total ?? allFiles.count)").textFont(11).foregroundStyle(FStyle.fgMuted(scheme))
                    Button("All") { selected = Set(allFiles.filter { !$0.overLimit }.prefix(200).map(\.path)) }.buttonStyle(.plain).textFont(12, weight: .medium).foregroundStyle(FStyle.fg(scheme))
                    Button("None") { selected = [] }.buttonStyle(.plain).textFont(12, weight: .medium).foregroundStyle(FStyle.fg(scheme))
                }
            }
            TextField("Search ignored files", text: $query).textFieldStyle(.roundedBorder).textFont(12)
                .accessibilityLabel("Search ignored files")
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    if source == nil {
                        Text(loadError ?? "Finding ignored files…").textFont(12).foregroundStyle(FStyle.fgMuted(scheme))
                    } else if shown.isEmpty {
                        Text(query.isEmpty ? "No ignored files to copy." : "No ignored files match.")
                            .textFont(12).foregroundStyle(FStyle.fgMuted(scheme))
                    }
                    ForEach(shown) { f in
                        Toggle(isOn: Binding(get: { picked.contains(f.path) }, set: { on in
                            var s = picked
                            if on { if s.count < 200 { s.insert(f.path) } } else { s.remove(f.path) }
                            selected = s
                        })) {
                            HStack {
                                Text(f.path).textFont(12, design: .monospaced).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Text(f.overLimit ? "Over 1 MB" : ByteCountFormatter.string(fromByteCount: Int64(f.size), countStyle: .file))
                                    .textFont(11).foregroundStyle(FStyle.fgMuted(scheme))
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

/// Choix enregistré par projet : dépôts cochés et branche de départ.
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

/// "Repositories in the new worktree: <sélection>" (brouillon en New worktree, projet à plusieurs dépôts) :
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

    // Simple mode (PLAN 2.3): advanced, like the workspace choice.
    var body: some View { advancedBody.advancedOnly() }

    @ViewBuilder private var advancedBody: some View {
        let st = state
        Button { open.toggle() } label: {
            HStack(spacing: 4) {
                FIcon(name: .folderGit, size: 12, color: st.needsChoice ? FStyle.hex(0xD9A23B) : FStyle.fgMuted(scheme))
                Text(st.label).textFont(12).foregroundStyle(st.needsChoice ? FStyle.hex(0xD9A23B) : FStyle.fgMuted(scheme)).lineLimit(1)
            }
            .padding(.horizontal, 6).frame(height: 24).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityLabel("Repositories in the new worktree: \(st.label)")
        .fPopover(isPresented: $open, id: "worktreeRepositories", placement: .aboveLeading) {
            VStack(alignment: .leading, spacing: 2) {
                if choices.count > RepositorySelection.autoSelectLimit {
                    TextField("Filter repositories", text: $filter).textFieldStyle(.roundedBorder).textFont(12)
                        .accessibilityLabel("Filter repositories").padding(.bottom, 4)
                }
                sectionLabel(st.needsChoice ? "Choose the repositories this chat works on" : "Each gets its own worktree on the chat's branch")
                if shown.isEmpty {
                    Text("No repositories match").textFont(13).foregroundStyle(FStyle.fgMuted(scheme)).padding(.horizontal, 8).frame(height: 28)
                }
                ForEach(shown) { r in
                    Toggle(isOn: Binding(get: { st.selected.contains(r.repositoryPath) }, set: { on in
                        let next = choices.compactMap { c -> String? in
                            (c.repositoryPath == r.repositoryPath ? on : st.selected.contains(c.repositoryPath)) ? c.repositoryPath : nil
                        }
                        WorktreeRepositoriesPrefs.setChosen(projectId, next); revision += 1
                    })) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(r.name).textFont(13)
                            if r.relativePath != r.name && r.relativePath != "." {
                                Text(r.relativePath).textFont(11).foregroundStyle(FStyle.fgMuted(scheme))
                            }
                        }
                    }
                    .toggleStyle(.checkbox).padding(.horizontal, 8).frame(height: 26)
                }
                Divider().padding(.vertical, 4)
                sectionLabel("Start from this branch where a repository has it")
                TextField("Each repository's default branch", text: Binding(get: { WorktreeRepositoriesPrefs.base(projectId) },
                                                                            set: { WorktreeRepositoriesPrefs.setBase(projectId, $0.trimmingCharacters(in: .whitespaces)); revision += 1 }))
                    .textFieldStyle(.roundedBorder).textFont(12).padding(.horizontal, 8)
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
            .fPopoverChrome()
        }
    }

    private func sectionLabel(_ t: String) -> some View {
        Text(t).textFont(12, weight: .medium).foregroundStyle(FStyle.fgMuted(scheme))
            .padding(.horizontal, 8).frame(minHeight: 26, alignment: .leading)
    }

    private func menuButton(_ t: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(t).textFont(13).foregroundStyle(FStyle.fg(scheme).opacity(disabled ? 0.4 : 1))
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 8).frame(height: 26).contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(disabled)
    }
}

// MARK: - Question en attente (tiroir au-dessus du composer)

/// État partagé du tiroir de question : option choisie, repli. Remis à zéro à chaque nouvelle demande.
@MainActor @Observable
final class PendingQuestionModel {
    static let shared = PendingQuestionModel()
    var requestId: String?
    var selected: String?
    /// Question à choix multiples : options cochées, envoyées dans l'ordre des options.
    var picked: Set<String> = []
    /// Demande à plusieurs questions : question affichée et brouillons.
    var index = 0
    /// Kept on this Mac per question: they survive another chat and a quit (#16).
    var drafts: [String: PendingUserInputDraft] = [:] { didSet { AnswerDraftStore.shared.keep(requestId, drafts) } }
    /// Refus du daemon (réponse incomplète, demande close).
    var error: String?

    /// Question courante d'une demande à plusieurs volets, nil pour une question simple.
    func question(_ item: TurnItem) -> UserInputQuestionDTO? {
        guard let qs = item.kind.questions, !qs.isEmpty else { return nil }
        return qs[min(index, qs.count - 1)]
    }
    var collapsed = false
    /// Envoi en cours (boutons désactivés, comme `isResponding`).
    var responding = false
    /// Un champ "Other" du questionnaire a le focus : les chiffres y sont tapés, pas choisis.
    var otherFocused = false
    /// Dictations in the typed answers of a form, per request: their audio stays until the host has them (#18).
    @ObservationIgnored private var takes: [String: [String]] = [:]

    func setAside(_ draft: String, for requestId: String) { takes[requestId, default: []].append(DictationDraftTakes.shared.setAside(draft)) }

    private func closed(_ requestId: String) { for k in takes.removeValue(forKey: requestId) ?? [] { DictationDraftTakes.shared.confirm(k) } }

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
        drafts = AnswerDraftStore.shared.answers(rid)
        error = nil
        collapsed = false
        responding = false
        otherFocused = false
    }

    /// Envoie les réponses du questionnaire (`respond_user_input.answers`).
    func submitForm(_ store: FondationStoreViewModel, item: TurnItem, answers: [String: UserInputAnswerDTO]) {
        guard let rid = item.kind.requestId, !responding else { return }
        responding = true
        error = nil
        Task {
            let err = await store.respondUserInput(threadId: item.threadId, requestId: rid, answers: answers)
            if let err { self.error = err; self.responding = false } else { AnswerDraftStore.shared.drop(rid); self.closed(rid) }
        }
    }

    /// "Skip" : ferme le questionnaire sans réponse (`dismiss_user_input`).
    func dismissForm(_ store: FondationStoreViewModel, item: TurnItem) {
        guard let rid = item.kind.requestId, !responding else { return }
        responding = true
        Task { if let e = await store.dismissUserInput(threadId: item.threadId, requestId: rid) { self.error = e; self.responding = false } else { self.closed(rid) } }
    }
}

/// Logique de la question ouverte (ThreadRouteView : `pending-user-input`).
@MainActor
enum PendingQuestion {
    /// Dernière question sans réponse du thread affiché, tant que son tour l'attend (une question
    /// d'un tour arrêté ou perdu ne s'affiche plus dans le tiroir).
    static func current(_ store: FondationStoreViewModel) -> TurnItem? {
        guard let page = store.currentPage else { return nil }
        let q = page.items.last { $0.kind.type == "user_input_request" && $0.kind.answer == nil && $0.kind.requestId != nil }
        guard let q else { return nil }
        if page.thread.id == q.threadId, !PendingRequest.isLive(q, runState: page.thread.runState) {
            return nil
        }
        return q
    }

    /// Placeholder du composer pendant une question.
    static func placeholder(_ store: FondationStoreViewModel, fallback: String) -> String {
        guard let q = current(store) else { return fallback }
        if let mq = PendingQuestionModel.shared.question(q) {
            if mq.options.isEmpty { return "Type your answer" }
            // Short: the options and Submit answer already say how to answer (UI grid S5, no text
            // that explains the UI). Return with a blank field still sends the selected option.
            return mq.allowsCustomAnswer ? "Type your own answer" : "Choose an option"
        }
        if (q.kind.options ?? []).isEmpty { return "Type your answer" }
        return "Type your own answer"
    }

    /// Réponse = texte tapé, sinon option choisie. Renvoie true si la question a pris l'envoi.
    /// `draft`: the draft of that text, whose dictations keep their audio until the host has the answer (#18).
    @discardableResult
    static func submit(_ store: FondationStoreViewModel, text: inout String, from draft: String) -> Bool {
        guard let q = current(store), let rid = q.kind.requestId else { return false }
        let m = PendingQuestionModel.shared
        if let mq = m.question(q) {
            // Plusieurs questions : le texte tapé répond à la question affichée, puis suivante ou envoi.
            guard !m.responding else { return true }
            let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !typed.isEmpty, mq.allowsCustomAnswer {
                m.drafts[mq.id] = PendingUserInput.setCustom(mq, m.drafts[mq.id], typed)
                m.setAside(draft, for: rid)
                text = ""
            }
            advance(store, item: q)
            return true
        }
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = typed.isEmpty ? (m.optionAnswer(q) ?? "") : typed
        guard !value.isEmpty, !m.responding else { return true }
        let takes = typed.isEmpty ? nil : DictationDraftTakes.shared.setAside(draft)
        text = ""
        answer(store, requestId: rid, threadId: q.threadId, value: value, typed: !typed.isEmpty, takes: takes)
        return true
    }

    /// Sends the answer to the question's own thread (the chat shown may change during the 200 ms
    /// option delay). A refused or lost answer leaves the question open and usable again: the
    /// window says why (MacActionFailureToast), the options and the close button come back for a retry, and
    /// typed words return to the field of that chat (#16).
    static func answer(_ store: FondationStoreViewModel, requestId: String, threadId: String?, value: String, typed: Bool = false, takes: String? = nil) {
        let m = PendingQuestionModel.shared
        guard !m.responding else { return }
        m.responding = true
        Task {
            let ok = await store.respondUserInput(threadId: threadId, requestId: requestId, answer: value)
            if !ok, m.requestId == requestId { m.responding = false }
            if let takes, let threadId { DictationDraftTakes.shared.settle(takes, delivered: ok, backTo: threadId) }
            if !ok, typed, let threadId { MessageOutbox.shared.reject(threadId, RejectedMessage(text: value, reason: "")) }
        }
    }

    /// Form: Return does what the card's main button does, the next question or Submit.
    static func advance(_ store: FondationStoreViewModel, item: TurnItem) {
        let m = PendingQuestionModel.shared
        guard let qs = item.kind.questions, !qs.isEmpty, !m.responding else { return }
        switch QuestionFormStep.after(min(m.index, qs.count - 1), qs, m.drafts) {
        case .show(let next): m.index = next
        case .submit: if let answers = PendingUserInput.answers(qs, m.drafts) { m.submitForm(store, item: item, answers: answers) }
        case .wait: break
        }
    }

    static func canSubmit(_ store: FondationStoreViewModel, text: String) -> Bool {
        guard let q = current(store) else { return false }
        let m = PendingQuestionModel.shared
        if m.question(q) != nil, let qs = q.kind.questions {
            return !m.responding && (!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || QuestionFormStep.after(min(m.index, qs.count - 1), qs, m.drafts) != .wait)
        }
        return !m.responding && (!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || m.optionAnswer(q) != nil)
    }
}

extension PendingQuestion {
    /// Composer button while a question waits. A form has its own Back, Skip and Next in the card:
    /// the composer shows its button only for a typed answer, so one action is not drawn twice.
    static func submitTitle(_ store: FondationStoreViewModel, text: String) -> String? {
        guard let q = current(store) else { return nil }
        guard let qs = q.kind.questions, !qs.isEmpty else { return "Submit answer" }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let i = min(PendingQuestionModel.shared.index, qs.count - 1)
        return QuestionFormCard.mainLabel(i + 1 < qs.count ? .show(i + 1) : .submit, index: i, count: qs.count)
    }
}

/// Tiroir (`Mw`/`Nw`, `data-chat-composer-top-drawer`) : en-tête repliable (Show/Hide the question
/// and its options, Dismiss question without answering), question, options numérotées 1 à 9.
/// Choisir une option (clic ou chiffre) l'envoie après 200 ms pour une question à choix unique.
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
        .e2eMarker("fd.question.card", value: item.kind.requestId ?? "")
    }

    /// En-tête : toute la ligne replie/déplie (Show/Hide), la croix est un bouton frère.
    private var header: some View {
        HStack(spacing: 0) {
            Button { model.collapsed.toggle() } label: {
                HStack(spacing: 8) {
                    QuestionStepTitle(count: item.kind.questions?.count ?? 1, index: model.index, layout: .mac)
                    if model.collapsed {
                        Rectangle().fill(ComposerDrawerStyle.outline(scheme)).frame(width: 1, height: 12)
                        Text(item.kind.prompt ?? "")
                            .textFont(14)
                            .foregroundStyle(ComposerDrawerStyle.secondary(scheme))
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Image(systemName: model.collapsed ? "chevron.up" : "chevron.down")
                        .glyphFont(11, weight: .medium)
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
                    model.dismissForm(store, item: item)
                } else {
                    PendingQuestion.answer(store, requestId: rid, threadId: item.threadId, value: "")
                }
            } label: {
                Image(systemName: "xmark")
                    .glyphFont(11, weight: .medium)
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
            formBody(qs)
        } else {
            singleQuestionBody
        }
    }

    /// Form (Claude `AskUserQuestion`, Codex `requestUserInput`), one question at a time: options with
    /// description and preview, "Other" field, Back, Skip and Next. Scrolls past 440 pt so the composer
    /// stays in view.
    private func formBody(_ qs: [UserInputQuestionDTO]) -> some View {
        @Bindable var m = model
        let card = QuestionFormCard(
            questions: qs, drafts: $m.drafts, active: $m.index, layout: .mac,
            responding: model.responding, error: model.error,
            dismissible: item.kind.dismissible == true,
            otherFocused: $m.otherFocused,
            onSubmit: { model.submitForm(store, item: item, answers: $0) },
            onDismiss: { model.dismissForm(store, item: item) })
            .padding(.leading, 24)
            .padding(.trailing, 16)
            .padding(.top, 4)
            .padding(.bottom, 8)
        return ViewThatFits(in: .vertical) {
            card
            ScrollView { card }.scrollIndicators(.automatic)
        }
        .frame(maxHeight: 440)
    }

    private var singleQuestionBody: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(item.kind.prompt ?? "")
                .textFont(14)
                .foregroundStyle(ComposerDrawerStyle.text(scheme).opacity(0.85))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 2)
            if multi && !options.isEmpty {
                // PendingUserInputCard : indice des questions à choix multiples.
                Text("Select all that apply")
                    .textFont(12)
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
                            Image(systemName: "checkmark").glyphFont(9, weight: .bold).foregroundStyle(FStyle.canvas(scheme))
                        }
                    }
                    .frame(width: 16, height: 16)
                } else {
                ZStack {
                    Circle().strokeBorder(ComposerDrawerStyle.text(scheme).opacity(0.55), lineWidth: 1)
                    if on {
                        Circle().fill(ComposerDrawerStyle.text(scheme))
                        Circle().fill(FStyle.canvas(scheme)).frame(width: 6, height: 6)
                    }
                }
                .frame(width: 16, height: 16)
                }
                Text(opt)
                    .textFont(14, weight: .medium)
                    .foregroundStyle(ComposerDrawerStyle.text(scheme).opacity(on ? 1 : 0.7))
                    .frame(maxWidth: .infinity, alignment: .leading)
                if i < 9 {
                    Text("\(i + 1)")
                        .textFont(11, weight: .medium)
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

    /// Choix unique, l'option est envoyée 200 ms après le choix. Choix multiples : coche ou décoche,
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
            PendingQuestion.answer(store, requestId: rid, threadId: item.threadId, value: opt)
        }
    }

    /// Les chiffres 1 à 9 (sans modificateur) choisissent une option tant que le tiroir est déplié.
    private func installKeys() {
        guard keyMonitor == nil else { return }
        let opts = options
        let multiQs = item.kind.questions ?? []
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { ev in
            let mods = ev.modifierFlags.intersection([.command, .control, .option])
            // Questionnaire : Tab / Maj+Tab et ← / → changent de question active quand le composer
            // est vide (le texte tapé garde ses flèches) et qu'aucun champ "Other" n'a le focus.
            if !multiQs.isEmpty, mods.isEmpty, [48, 123, 124].contains(ev.keyCode), ev.window?.attachedSheet == nil {
                let composerEmpty = (ev.window?.firstResponder as? NSTextView)?.string.isEmpty ?? true
                let moved: Bool = MainActor.assumeIsolated {
                    let m = PendingQuestionModel.shared
                    guard !m.collapsed, !m.responding, !m.otherFocused, composerEmpty else { return false }
                    let back = ev.keyCode == 123 || (ev.keyCode == 48 && ev.modifierFlags.contains(.shift))
                    let n = multiQs.count
                    m.index = (min(m.index, n - 1) + (back ? n - 1 : 1)) % n
                    return true
                }
                if moved { return nil }
            }
            // Lit `event.key` : le caractère produit (AZERTY : Maj+2 donne "2").
            guard mods.isEmpty, let ch = ev.characters, ch.count == 1, let n = Int(ch),
                  (1...9).contains(n), ev.window?.attachedSheet == nil,
                  !Self.typingText(ev.window?.firstResponder) else { return ev }
            let repeatKey = ev.isARepeat
            let handled: Bool = MainActor.assumeIsolated {
                let m = PendingQuestionModel.shared
                guard !m.collapsed, !m.responding else { return false }
                if !multiQs.isEmpty {
                    // Form: the digit checks the option of the question shown (not in an "Other" field),
                    // a single choice then shows the next question, as a click does.
                    guard !m.otherFocused else { return false }
                    let i = min(m.index, multiQs.count - 1)
                    let q = multiQs[i]
                    guard n <= q.options.count else { return false }
                    if !repeatKey {
                        let option = q.options[n - 1], request = m.requestId
                        m.drafts[q.id] = PendingUserInput.toggle(q, m.drafts[q.id], option.answerValue)
                        if QuestionFormStep.movesOnPick(i, multiQs, option) {
                            Task { @MainActor in
                                try? await Task.sleep(for: QuestionFormStep.pickDelay)
                                guard m.requestId == request, m.index == i, !m.responding else { return }
                                m.index = i + 1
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

    /// A digit is text, not an answer, in any field but the empty composer: a search field, the
    /// "Other" answer, a draft in progress (UI audit Mac #2).
    private static func typingText(_ responder: NSResponder?) -> Bool {
        guard let editor = responder as? NSTextView, editor.isEditable else { return false }
        if !editor.string.isEmpty { return true }
        return (editor.delegate as? NSTextField)?.accessibilityLabel()?.hasPrefix("Message") != true
    }

    private func removeKeys() {
        if let m = keyMonitor { NSEvent.removeMonitor(m) }
        keyMonitor = nil
    }
}

/// Composer button while a question waits: "Submit answer", or "Next" in a form; off without an answer.
struct ComposerSubmitAnswerButton: View {
    @Environment(\.colorScheme) private var scheme
    let title: String
    let enabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .textFont(13, weight: .medium)
                .foregroundStyle(enabled ? FStyle.canvas(scheme) : FStyle.fgMuted(scheme))
                .padding(.horizontal, 16)
                .frame(height: 28)
                .background(Capsule().fill(enabled ? FStyle.fg(scheme) : FStyle.fg(scheme).opacity(0.12)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .keyboardShortcut(.return, modifiers: .command)
        .accessibilityLabel(title)
    }
}

// MARK: - Citation de sélection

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

    /// "Comments can contain up to N characters" ("Shorten comment" au-delà).
    static let maxComment = 2000
}

/// The composer's light zoom while it travels between the home (middle) and a chat (bottom), in
/// FondationMacApp's conversationStage: it dips to 97 % and comes back, so the move reads as one object
/// changing place. Restarted from its current value when the trigger flips mid-way. Reduce Motion: the
/// composer neither moves nor zooms, it fades in at its new place.
struct ComposerTravel: ViewModifier {
    let trigger: Bool
    let reduceMotion: Bool

    struct Frame {
        var scale: CGFloat = 1
        var opacity: Double = 1
    }

    func body(content: Content) -> some View {
        content
            // Only for the move itself: at any other change the content would jump while its place, outside of this zoom, still
            // moves. An image added pushed the composer under the edge of the window for a moment (#25).
            .transaction(value: trigger) { t in if reduceMotion { t.animation = nil } }
            .keyframeAnimator(initialValue: Frame(), trigger: trigger) { view, f in
                view.scaleEffect(f.scale).opacity(f.opacity)
            } keyframes: { _ in
                KeyframeTrack(\.scale) {
                    CubicKeyframe(reduceMotion ? 1 : 0.97, duration: 0.12)
                    CubicKeyframe(1, duration: 0.2) // never past its size (#26)
                }
                KeyframeTrack(\.opacity) {
                    MoveKeyframe(reduceMotion ? 0 : 1)
                    LinearKeyframe(1, duration: 0.18)
                }
            }
    }
}

/// The home's greeting above the composer (FondationMacApp homeGreeting): the question with the project
/// picker, then "or start without a project", or the triage hero.
struct MacHomeGreetingView: View {
    @Environment(\.colorScheme) private var scheme
    let triage: Bool
    let project: Project?
    let projects: [Project]
    let shortcut: String
    let onPick: (String) -> Void
    let onAdd: () -> Void
    let onStartWithout: () -> Void

    var body: some View {
        if triage { TriageDraftHero() } else {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                if project?.isNoProject == true {
                    Text("What should we work on")
                } else {
                Text(project == nil ? "What should we build" : "What should we build in ")
                }
                if let project, !project.isNoProject {
                    DraftProjectPicker(project: project, projects: projects, shortcut: shortcut,
                                       onPick: onPick, onAdd: onAdd, onStartWithout: onStartWithout)
                }
                Text("?")
            }
            .textFont(30)
            .kerning(-0.75)
            .foregroundStyle(FStyle.fg(scheme))
            .frame(height: 36)
            .padding(.bottom, 8)
            NoProjectSubtitle(project: project, projects: projects, shortcut: shortcut,
                              onPick: onPick, onStartWithout: onStartWithout, onAdd: onAdd)
                .frame(height: 24)
                .padding(.bottom, 16)
        }
        }
    }
}

/// The row under the home composer: workspace (local or new worktree), repositories, branch.
struct MacHomeFooter<Picker: View>: View {
    let store: FondationStoreViewModel
    let projectId: String?
    @Binding var useWorktree: Bool
    @Binding var repositories: [ProjectRepository]
    let popovers: ShellPopoverFlags
    @ViewBuilder let branchPicker: () -> Picker

    var body: some View {
        HStack(spacing: 4) {
            WorkspaceMenuButton(useWorktree: $useWorktree, previous: store.previousWorktree(projectId: projectId))
                .task(id: projectId) {
                    guard let pid = projectId else { repositories = []; return }
                    repositories = (try? await CloneToMachineAPI.repositories(base: store.baseURL, projectId: pid)) ?? []
                }
            // "Repositories in the new worktree" pour un projet à plusieurs dépôts, en New worktree.
            if useWorktree, let pid = projectId, repositories.count > 1 {
                WorktreeRepositoriesButton(projectId: pid, choices: repositories)
            }
            Spacer(minLength: 4)
            PopoverFlagHost(flags: popovers, flag: \.newBranch) { open in
                Button { open.wrappedValue.toggle() } label: {
                    ComposerFooterLabel(icon: .branch, text: store.gitStatus?.branch ?? "main", active: open.wrappedValue)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Branch: \(store.gitStatus?.branch ?? "main")")
                .fPopover(isPresented: open, id: "newBranch", placement: .aboveTrailing) { branchPicker() }
            }
            // Permission mode: shield chip in the composer row (ComposerPermissionChip, THR-3).
        }
        .padding(.horizontal, 8)
        .padding(.top, 8)
        .frame(height: 32)
    }
}
