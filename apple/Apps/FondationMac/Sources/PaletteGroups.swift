import FondationKit
import SwiftUI

// [menus] Design review NAV-4: the command palette's root actions in groups (Suggested, Create,
// Go to, Bots, View) with one SF Symbol per concept (CORE-3). Projects, Chats and Settings stay in
// FondationMacApp.paletteSections. Every entry calls an action the root view hands in.

/// What the palette's actions need from the root view.
struct PaletteGroupsContext {
    /// Project of the draft ("New chat in <project>").
    var draftProject: (id: String, name: String)?
    /// Active project and whether it is pinned.
    var activeProject: (id: String, name: String, pinned: Bool)?
    var hasThread: Bool
    var workflows: Bool
    var glyph: (String) -> String
    var newChatIn: (String) -> Void
    var newChatInSections: () -> [PaletteSection]
    var newChatWithoutProject: () -> Void
    var newBot: () -> Void
    var newProject: () -> Void
    var addProject: () -> Void
    var triage: () -> Void
    var find: () -> Void
    var goToFile: () -> Void
    var searchContents: () -> Void
    var open: (MainPage) -> Void
    var settings: (SettingsPage?) -> Void
    var mcp: () -> Void
    var themes: () -> [PaletteSection]
    var appearances: () -> [PaletteSection]
    var toggleProjectPin: (String) -> Void
    var openBot: (String) -> Void
}

@MainActor
enum PaletteGroups {
    static func sections(_ c: PaletteGroupsContext, store: FondationStoreViewModel, query: String) -> [PaletteSection] {
        let threadTerms = ["thread", "chat", "new"]
        var create: [PaletteEntry] = []
        if let p = c.draftProject {
            create.append(.init(id: "new", title: "New chat in", bold: p.name, icon: .newThread, symbol: "square.and.pencil", shortcut: c.glyph("chat.new"),
                                terms: threadTerms, kind: .action { c.newChatIn(p.id) }))
        }
        create.append(.init(id: "newin", title: "New chat in...", icon: .newThread, symbol: "square.and.pencil", terms: threadTerms, kind: .submenu(c.newChatInSections)))
        create.append(.init(id: "newwithout", title: "New chat without a project", icon: .newThread, symbol: "square.and.pencil", shortcut: c.glyph("chat.newWithoutProject"),
                            terms: ["new thread", "no project", "without project", "none", "chat"], kind: .action(c.newChatWithoutProject)))
        create.append(.init(id: "newbot", title: "New bot", icon: .bot, symbol: "cpu", terms: ["bot", "agent", "create"], kind: .action(c.newBot)))
        create.append(.init(id: "newproject", title: "New project", icon: .folder, symbol: "folder.badge.plus", keepOpen: true, kind: .action(c.newProject)))
        create.append(.init(id: "add", title: "Add project", icon: .folder, symbol: "folder", keepOpen: true, kind: .action(c.addProject)))
        create.append(.init(id: "triage", title: "Triage an issue", description: "An agent investigates a Fondation problem and helps file an issue", icon: .issues,
                            symbol: "stethoscope", kind: .action(c.triage)))

        var goTo: [PaletteEntry] = []
        if c.hasThread {
            goTo.append(.init(id: "find", title: "Find in current chat", icon: .search, symbol: "text.magnifyingglass", shortcut: c.glyph("chat.find"),
                              terms: ["thread"], kind: .action(c.find)))
        }
        goTo.append(.init(id: "gotofile", title: "Go to file", icon: .files, symbol: "doc.text.magnifyingglass", shortcut: c.glyph("filePicker.toggle"), keepOpen: true,
                          kind: .action(c.goToFile)))
        goTo.append(.init(id: "searchcontents", title: "Search project contents", icon: .search, symbol: "magnifyingglass", shortcut: c.glyph("projectSearch.toggle"), keepOpen: true,
                          kind: .action(c.searchContents)))
        goTo.append(.init(id: "prs", title: "Pull requests", icon: .pullRequests, symbol: "arrow.triangle.pull", terms: ["open"], kind: .action { c.open(.pullRequests) }))
        goTo.append(.init(id: "issues", title: "Issues", icon: .issues, symbol: "smallcircle.filled.circle", terms: ["open"], kind: .action { c.open(.issues) }))
        goTo.append(.init(id: "usage", title: "Usage", icon: .usage, symbol: "chart.bar", shortcut: c.glyph("usage.open"), terms: ["open"], kind: .action { c.open(.usage) }))
        goTo.append(.init(id: "health", title: "Health", icon: .usage, symbol: "heart.text.square", terms: ["open"], kind: .action { c.open(.health) }))
        if c.workflows {
            goTo.append(.init(id: "workflows", title: "Workflows", icon: .issues, symbol: "point.3.connected.trianglepath.dotted", terms: ["open"], kind: .action { c.open(.workflows) }))
        }
        goTo.append(.init(id: "settings", title: "Settings", icon: .settings, symbol: "gearshape", shortcut: "⌘,", terms: ["open"], kind: .action { c.settings(nil) }))
        if c.activeProject != nil {
            goTo.append(.init(id: "projectsettings", title: "Project settings", icon: .settings, symbol: "gearshape", kind: .action { c.settings(.projects) }))
        }
        goTo.append(.init(id: "mcp", title: "Use Fondation in another app (MCP)", icon: .link, symbol: "link", kind: .action(c.mcp)))

        let bots = PaletteBots.entries(store: store, open: c.openBot)

        var view: [PaletteEntry] = []
        view.append(.init(id: "theme", title: "Change theme", icon: .star, symbol: "paintpalette", shortcut: c.glyph("theme.select"), kind: .submenu(c.themes)))
        view.append(.init(id: "appearance", title: "Change appearance", icon: .zap, symbol: "circle.lefthalf.filled", shortcut: c.glyph("appearance.cycle"),
                          kind: .submenu(c.appearances)))
        if let p = c.activeProject {
            view.append(.init(id: "pinproject", title: p.pinned ? "Unpin project" : "Pin project", bold: p.name, icon: .star, symbol: p.pinned ? "pin.slash" : "pin",
                              kind: .action { c.toggleProjectPin(p.id) }))
        }

        // Simple interface: advanced commands (Issues, triage, Workflows, MCP) appear only in advanced mode.
        if !UIMode.isAdvanced {
            create.removeAll { PaletteEntry.advancedActionIds.contains($0.id) }
            goTo.removeAll { PaletteEntry.advancedActionIds.contains($0.id) }
            view.removeAll { PaletteEntry.advancedActionIds.contains($0.id) }
        }

        // Suggested: up to 3 entries for the moment (a bot that needs you, the open chat, a new chat).
        var suggested: [PaletteEntry] = []
        if let b = PaletteBots.suggestion(store: store, open: c.openBot) { suggested.append(b) }
        if let find = goTo.first(where: { $0.id == "find" }) { suggested.append(find) }
        if let new = create.first { suggested.append(new) }

        var out: [PaletteSection] = []
        // An entry shows once: a suggested one leaves its own group while Suggested is on screen.
        let promoted = query.isEmpty ? Array(suggested.prefix(3)) : []
        if !promoted.isEmpty {
            out.append(PaletteSection(label: "Suggested", items: promoted.map { e in
                PaletteEntry(id: "suggested:" + e.id, title: e.title, bold: e.bold, description: e.description, icon: e.icon, symbol: e.symbol,
                             shortcut: e.shortcut, badge: e.badge, terms: e.terms, keepOpen: e.keepOpen, kind: e.kind)
            }))
        }
        for (label, items) in [("Create", create), ("Go to", goTo), ("Bots", bots), ("View", view)] {
            let a = items.filter { e in e.matches(query) && !promoted.contains { $0.id == e.id } }
            if !a.isEmpty { out.append(PaletteSection(label: label, items: a)) }
        }
        return out
    }
}
