import Testing
@testable import FondationKit

/// Onglets du panneau droit : fermer le dernier onglet garde le panneau ouvert (règle T3).
struct PanelTabsModelTests {
    private enum S: Hashable { case diff, terminal, browser }

    @Test func closingLastTabKeepsPanelOpenOnLauncher() {
        var m = PanelTabsModel<S>(tabs: [.terminal], active: .terminal)
        m.close(.terminal, fallback: .diff)
        #expect(m.panelOpen)
        #expect(m.tabs.isEmpty)
        #expect(m.showsLauncher)
        #expect(m.active == .diff)
        #expect(m.closed == [.terminal])
    }

    @Test func closingActiveTabActivatesLastRemaining() {
        var m = PanelTabsModel<S>(tabs: [.diff, .terminal, .browser], active: .terminal)
        m.close(.terminal, fallback: .diff)
        #expect(m.tabs == [.diff, .browser])
        #expect(m.active == .browser)
        m.close(.diff, fallback: .diff)
        #expect(m.active == .browser)
        #expect(m.panelOpen)
    }

    @Test func closingUnknownTabIsNoop() {
        var m = PanelTabsModel<S>(tabs: [.diff], active: .diff)
        m.close(.browser, fallback: .diff)
        #expect(m == PanelTabsModel<S>(tabs: [.diff], active: .diff))
    }

    @Test func closingAllTabsKeepsPanelOpen() {
        var m = PanelTabsModel<S>(tabs: [.diff, .terminal, .browser], active: .diff)
        for t in m.tabs { m.close(t, fallback: .diff) }
        #expect(m.tabs.isEmpty)
        #expect(m.panelOpen)
        #expect(m.showsLauncher)
    }

    @Test func blankTabBecomesActiveWhenLastTabCloses() {
        var m = PanelTabsModel<S>(tabs: [.diff], active: .diff, blankTabShown: true)
        m.close(.diff, fallback: .diff)
        #expect(m.blankTabActive)
        #expect(m.panelOpen)
    }

    @Test func commandWClosesTabThenPanel() {
        var m = PanelTabsModel<S>(tabs: [.diff], active: .diff)
        #expect(m.closeTarget == .tab(.diff))
        var handled = m.performClose(fallback: .diff)
        #expect(handled)
        #expect(m.panelOpen)
        #expect(m.showsLauncher)
        // Second ⌘W sur le panneau vide : ferme le panneau, jamais la fenêtre.
        #expect(m.closeTarget == .panel)
        handled = m.performClose(fallback: .diff)
        #expect(handled)
        #expect(!m.panelOpen)
        // Panneau fermé : le raccourci n'est plus pour lui.
        #expect(m.closeTarget == .none)
        handled = m.performClose(fallback: .diff)
        #expect(!handled)
    }

    @Test func commandWClosesBlankTabBeforePanel() {
        var m = PanelTabsModel<S>(tabs: [], active: .diff, blankTabShown: true, blankTabActive: true)
        #expect(m.closeTarget == .blankTab)
        m.performClose(fallback: .diff)
        #expect(!m.blankTabShown)
        #expect(m.panelOpen)
        #expect(m.closeTarget == .panel)
    }

    @Test func commandWOnBlankTabKeepsOtherTabs() {
        var m = PanelTabsModel<S>(tabs: [.diff], active: .diff, blankTabShown: true, blankTabActive: true)
        m.performClose(fallback: .diff)
        #expect(m.tabs == [.diff])
        #expect(!m.showsLauncher)
        #expect(m.closeTarget == .tab(.diff))
    }
}
