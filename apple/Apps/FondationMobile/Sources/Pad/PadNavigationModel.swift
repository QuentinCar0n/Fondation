import FondationKit
import Foundation
import Observation

// État de navigation du shell iPad : testable, sans code de vue.

/// Onglets de la barre latérale iPad.
enum PadTab: String, Hashable, CaseIterable { case chats, bots, pullRequests, issues, usage, settings }

/// État de l'inspecteur (colonne de droite) d'un fil.
struct PadInspectorState: Equatable { var isOpen = false; var surface: MobileSurface = .diff }

/// Intentions de navigation que les points d'entrée (push, deep link, raccourcis) envoient au modèle.
enum PadEntry: Equatable {
    case openThread(String)
    case draft(projectId: String?)
    case compose
    /// Back to the new chat that is being dictated. `homeProjectId`: the project of the start page's draft.
    case dictationDraft(key: String, homeProjectId: String?)
    case screen(MobileScreensRoute)
    case replaceScreen(MobileScreensRoute, root: Bool)
    case replaceTop(threadId: String, instant: Bool)
    case threadNotFound(String)
    case prStartThread(projectId: String, threadId: String?, text: String)
    case openSettings
}

@MainActor @Observable final class PadNavigationModel {
    /// Onglet courant de la barre latérale.
    var tab: PadTab = .chats
    /// Fil ou brouillon sélectionné dans Chats ; nil = accueil composer.
    var chatsSelection: MobileRoute?
    /// Pages poussées au-dessus de la sélection (`.screen`).
    var chatsPath: [MobileRoute] = []
    /// Projet choisi dans le menu de la liste de Chats : elle n'affiche que ses fils ; nil = tous.
    var chatsProjectFilter: String?
    /// Bot sélectionné dans l'onglet Bots.
    var botSelection: String?
    /// Pull request sélectionnée dans l'onglet PRs.
    var pullRequestSelection: MobilePullRequest.ID?
    /// Issue sélectionnée dans l'onglet Issues.
    var issueSelection: AnyHashable?
    /// Page sélectionnée dans les réglages.
    var settingsSelection: String?
    /// Fils introuvables (ouverts via push ou lien, absents du serveur).
    var unavailableThreads: Set<String> = []
    /// Fil sélectionné déclaré introuvable : sa sélection est effacée, le détail affiche « Thread not found »
    /// jusqu'à la prochaine sélection ou « New chat ».
    var lastUnavailableThread: String?
    /// Texte à insérer dans le composer de sa cible ; consommé par `takePendingInsert`.
    private(set) var pendingInsert: (threadId: String?, projectId: String, text: String)?

    private var inspectors: [String: PadInspectorState] = [:]

    init() {}

    /// Applique une intention de navigation.
    func route(_ entry: PadEntry) {
        switch entry {
        case .openThread(let id):
            select(.thread(id))
        case .draft(let projectId):
            select(.draft(projectId))
        case .compose:
            tab = .chats
            chatsSelection = nil
            lastUnavailableThread = nil
            chatsPath = []
        case .dictationDraft(let key, let homeProjectId):
            let draft = MobileRoute.draft(MobileVoiceKey.projectId(ofDraft: key))
            // The start page can hold that draft too: the page already open on it stays (#18).
            if key == Self.draftKey(homeProjectId), chatsSelection != draft { route(.compose); return }
            select(draft)
        case .screen(let r):
            tab = .chats
            chatsPath.append(.screen(r))
        case .replaceScreen(let r, let root):
            tab = .chats
            if root || chatsPath.isEmpty { chatsPath = [.screen(r)] } else { chatsPath[chatsPath.count - 1] = .screen(r) }
        case .replaceTop(let threadId, let instant):
            if instant {
                // Premier envoi depuis l'accueil ou un brouillon ; ignoré sur un autre fil.
                switch chatsSelection {
                case nil: guard tab == .chats else { return }
                case .draft: break
                default: return
                }
            }
            if let key = Self.inspectorKey(chatsSelection), key != threadId,
               let state = inspectors.removeValue(forKey: key) { inspectors[threadId] = state }
            select(.thread(threadId))
        case .threadNotFound(let id):
            unavailableThreads.insert(id)
            if chatsSelection == .thread(id) { chatsSelection = nil; chatsPath = []; lastUnavailableThread = id }
        case .prStartThread(let projectId, let threadId, let text):
            pendingInsert = (threadId, projectId, text)
            select(threadId.map { .thread($0) } ?? .draft(projectId))
        case .openSettings:
            tab = .settings
        }
    }

    /// Tabs shown, in `PadTab.allCases` order (navigation flow 2026-12-19): Chats, PR / Issues, Usage, and
    /// Settings, always shown. Pull requests and Issues share one tab with a toggle (MobilePullRequestsTab):
    /// it shows while either list is on, and `.issues` is never a tab of its own. Bots is no longer a tab:
    /// it is a page of Chats (the sidebar's Bots section, the More menu on iPhone).
    func visibleTabs(hiddenTabsRaw: String) -> [PadTab] {
        let enabled = Set(MobileScreensNavigationSections.enabled(hiddenTabsRaw))
        let named: [PadTab: String] = [.chats: "Chats", .usage: "Usage"]
        return PadTab.allCases.filter { tab in
            switch tab {
            case .issues, .bots: false
            case .pullRequests: enabled.contains("PRs") || enabled.contains("Issues")
            default: named[tab].map(enabled.contains) ?? true
            }
        }
    }

    /// Choisit un onglet ; un onglet masqué donne Chats (la sélection ne vise jamais un onglet absent).
    /// `.issues` opens the shared tab on its Issues list.
    func setTab(_ tab: PadTab, hiddenTabsRaw: String) {
        if tab == .bots { route(.screen(.bots())); return }
        var tab = tab
        if tab == .issues {
            UserDefaults.standard.set("issues", forKey: MobilePullRequestsTab.reviewSectionKey)
            tab = .pullRequests
        }
        self.tab = visibleTabs(hiddenTabsRaw: hiddenTabsRaw).contains(tab) ? tab : .chats
    }

    /// Replie sur Chats si l'onglet courant vient d'être masqué.
    func applyHiddenTabs(_ hiddenTabsRaw: String) {
        if !visibleTabs(hiddenTabsRaw: hiddenTabsRaw).contains(tab) { tab = .chats }
    }

    /// État de l'inspecteur d'un fil (clé `draft:<projet>` pour un brouillon).
    func inspector(for threadId: String) -> PadInspectorState { inspectors[threadId] ?? PadInspectorState() }

    /// Remplace l'état de l'inspecteur d'un fil.
    func setInspector(_ state: PadInspectorState, for threadId: String) { inspectors[threadId] = state }

    /// Ouvre ou ferme l'inspecteur d'un fil.
    func toggleInspector(for threadId: String) {
        var s = inspector(for: threadId)
        s.isOpen.toggle()
        inspectors[threadId] = s
    }

    /// Rend et consomme le texte en attente si la cible correspond, sinon nil.
    func takePendingInsert(threadId: String?, projectId: String?) -> String? {
        guard let p = pendingInsert, p.threadId == threadId, projectId == nil || projectId == p.projectId else { return nil }
        pendingInsert = nil
        return p.text
    }

    /// Clé d'inspecteur d'un brouillon.
    static func draftKey(_ projectId: String?) -> String { "draft:\(projectId ?? "")" }

    private static func inspectorKey(_ route: MobileRoute?) -> String? {
        switch route {
        case .thread(let id): id
        case .draft(let pid): draftKey(pid)
        default: nil
        }
    }

    private func select(_ route: MobileRoute) {
        if case .thread(let id) = route { unavailableThreads.remove(id) }
        lastUnavailableThread = nil
        tab = .chats
        chatsSelection = route
        chatsPath = []
    }
}
