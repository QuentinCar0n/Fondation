import Foundation

/// Onglets du panneau droit (T3 RightPanelTabs), sans SwiftUI pour rester testable.
///
/// Fermer le dernier onglet (sans onglet vierge restant) ferme aussi le panneau : un panneau vide
/// n'a rien à montrer. Choix de Quentin, différent de T3 qui le laissait sur « Open a surface ».
///
/// ⌘W (rightPanel.close) ferme l'onglet actif, ou l'onglet vierge « New tab ». Sur un panneau déjà
/// vide, un second ⌘W ferme le panneau, comme un navigateur ferme la fenêtre qui n'a plus d'onglet :
/// la fenêtre elle-même n'est jamais fermée par ce raccourci tant que le panneau est ouvert.
public struct PanelTabsModel<Tab: Hashable>: Equatable {
    public var tabs: [Tab]
    public var active: Tab
    public var blankTabShown: Bool
    public var blankTabActive: Bool
    /// Pile des onglets fermés (⇧⌘T les rouvre).
    public var closed: [Tab]
    public var panelOpen: Bool

    public init(tabs: [Tab], active: Tab, blankTabShown: Bool = false, blankTabActive: Bool = false,
                closed: [Tab] = [], panelOpen: Bool = true) {
        self.tabs = tabs
        self.active = active
        self.blankTabShown = blankTabShown
        self.blankTabActive = blankTabActive
        self.closed = closed
        self.panelOpen = panelOpen
    }

    /// Le panneau montre « Open a surface » : aucun onglet, ou l'onglet vierge actif.
    public var showsLauncher: Bool { tabs.isEmpty || blankTabActive }

    /// Ferme un onglet. `fallback` devient la surface active quand il ne reste aucun onglet, pour que
    /// les bascules (⌘J, ⌘D) ne croient pas fermer une surface déjà fermée. Le dernier onglet fermé
    /// ferme le panneau, sauf s'il reste l'onglet vierge.
    public mutating func close(_ tab: Tab, fallback: Tab) {
        guard let i = tabs.firstIndex(of: tab) else { return }
        tabs.remove(at: i)
        closed.append(tab)
        if active == tab { active = tabs.last ?? fallback }
        if tabs.isEmpty {
            if blankTabShown { blankTabActive = true } else { panelOpen = false }
        }
    }

    /// Ferme l'onglet vierge ; s'il était le dernier, le panneau se ferme aussi.
    public mutating func closeBlankTab() {
        blankTabShown = false
        blankTabActive = false
        if tabs.isEmpty { panelOpen = false }
    }

    /// Ce que ⌘W ferme dans l'état courant.
    public enum CloseTarget: Equatable {
        case tab(Tab)
        case blankTab
        case panel
        /// Panneau fermé : le raccourci n'est pas pour lui.
        case none
    }

    public var closeTarget: CloseTarget {
        guard panelOpen else { return .none }
        if blankTabActive { return .blankTab }
        if !tabs.isEmpty, tabs.contains(active) { return .tab(active) }
        return .panel
    }

    /// ⌘W. Rend `false` quand le panneau est fermé (le raccourci passe alors à la suite).
    @discardableResult
    public mutating func performClose(fallback: Tab) -> Bool {
        switch closeTarget {
        case .tab(let t): close(t, fallback: fallback)
        case .blankTab: closeBlankTab()
        case .panel: panelOpen = false
        case .none: return false
        }
        return true
    }
}
