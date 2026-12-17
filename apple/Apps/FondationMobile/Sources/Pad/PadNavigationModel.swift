import FondationKit
import Foundation
import Observation

// État de navigation du shell iPad : testable, sans code de vue.

/// Onglets de la barre latérale iPad.
enum PadTab: String, Hashable, CaseIterable { case chats, bots, pullRequests, issues, usage, settings }

/// Entrée de la barre latérale : un onglet, un projet de Chats (liste filtrée) ou tous les chats.
enum PadSidebarItem: Hashable { case tab(PadTab), project(String), allChats }

/// État de l'inspecteur (colonne de droite) d'un fil.
struct PadInspectorState: Equatable { var isOpen = false; var surface: MobileSurface = .diff }

/// Intentions de navigation que les points d'entrée (push, deep link, raccourcis) envoient au modèle.
enum PadEntry: Equatable {
    case openThread(String)
    case draft(projectId: String?)
    case compose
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
    /// Projet choisi dans la barre latérale : la liste de Chats n'affiche que ses fils ; nil = tous.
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

    /// Onglets affichés, dans l'ordre de `PadTab.allCases` ; Bots et Réglages restent toujours visibles.
    func visibleTabs(hiddenTabsRaw: String) -> [PadTab] {
        let enabled = Set(MobileScreensNavigationSections.enabled(hiddenTabsRaw))
        let named: [PadTab: String] = [.chats: "Chats", .pullRequests: "PRs", .issues: "Issues", .usage: "Usage"]
        return PadTab.allCases.filter { tab in named[tab].map(enabled.contains) ?? true }
    }

    /// Choisit un onglet ; un onglet masqué donne Chats (la sélection ne vise jamais un onglet absent).
    func setTab(_ tab: PadTab, hiddenTabsRaw: String) {
        self.tab = visibleTabs(hiddenTabsRaw: hiddenTabsRaw).contains(tab) ? tab : .chats
    }

    /// Entrée de barre latérale choisie : un projet filtre Chats, « All chats » et l'onglet Chats retirent le filtre.
    func select(_ item: PadSidebarItem, hiddenTabsRaw: String) {
        switch item {
        case .project(let id):
            tab = .chats
            chatsProjectFilter = id
        case .allChats:
            tab = .chats
            chatsProjectFilter = nil
        case .tab(let t):
            setTab(t, hiddenTabsRaw: hiddenTabsRaw)
            if tab == .chats { chatsProjectFilter = nil }
        }
    }

    /// Entrée de barre latérale courante (jamais un onglet masqué, ni `.tab(.chats)`).
    func sidebarItem(hiddenTabsRaw: String) -> PadSidebarItem {
        let t = visibleTabs(hiddenTabsRaw: hiddenTabsRaw).contains(tab) ? tab : .chats
        guard t == .chats else { return .tab(t) }
        return chatsProjectFilter.map(PadSidebarItem.project) ?? .allChats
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
