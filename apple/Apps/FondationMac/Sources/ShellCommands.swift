import AppKit
import FondationKit
import SwiftUI

// ── Raccourcis globaux T3 : routeur clavier qui lit les raccourcis effectifs (Settings › Keybindings) ──

/// Contexte des clauses `when` de T3 (`!terminalFocus && rightPanelOpen`, etc.).
struct ShellKeyContext {
    var flags: [String: Bool]
    func value(_ k: String) -> Bool {
        switch k {
        case "isMac", "isDesktop": return true
        case "true": return true
        case "false": return false
        default: return flags[k] ?? false
        }
    }
}

/// Évalue une clause `when` T3 : identifiants, `!`, `&&`, `||`, parenthèses. Vide = toujours.
enum WhenClause {
    static func eval(_ src: String, _ ctx: ShellKeyContext) -> Bool {
        let tokens = tokenize(src)
        guard !tokens.isEmpty else { return true }
        var i = 0
        func peek() -> String? { i < tokens.count ? tokens[i] : nil }
        func orExpr() -> Bool {
            var v = andExpr()
            while peek() == "||" { i += 1; let r = andExpr(); v = v || r }
            return v
        }
        func andExpr() -> Bool {
            var v = unary()
            while peek() == "&&" { i += 1; let r = unary(); v = v && r }
            return v
        }
        func unary() -> Bool {
            if peek() == "!" { i += 1; return !unary() }
            if peek() == "(" { i += 1; let v = orExpr(); if peek() == ")" { i += 1 }; return v }
            guard let t = peek() else { return false }
            i += 1
            return ctx.value(t)
        }
        return orExpr()
    }

    static func tokenize(_ s: String) -> [String] {
        var out: [String] = []
        var cur = ""
        let chars = Array(s)
        var j = 0
        func flush() { if !cur.isEmpty { out.append(cur); cur = "" } }
        while j < chars.count {
            let c = chars[j]
            if c == " " { flush() }
            else if c == "(" || c == ")" || c == "!" { flush(); out.append(String(c)) }
            else if (c == "&" || c == "|"), j + 1 < chars.count, chars[j + 1] == c { flush(); out.append(String([c, c])); j += 1 }
            else { cur.append(c) }
            j += 1
        }
        flush()
        return out
    }
}

@MainActor
final class ShellKeyRouter {
    private var monitor: Any?
    /// Renvoie true si la commande a été traitée (l'évènement est alors consommé).
    var handle: (String) -> Bool = { _ in false }
    var context: () -> ShellKeyContext = { ShellKeyContext(flags: [:]) }
    /// Désactive le routeur (enregistrement d'un raccourci, dialogue modal).
    var suspended: () -> Bool = { false }
    /// Scripts de projet avec raccourci ("⌘⇧R") : commande `script.<id>.run`.
    var scripts: () -> [ProjectScript] = { [] }
    private(set) var lastInvalid = false

    func install() {
        guard monitor == nil else { return }
        checkConfiguration()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            nonisolated(unsafe) let e = event
            let consumed = MainActor.assumeIsolated { self.route(e) }
            return consumed ? nil : event
        }
    }

    func uninstall() { if let m = monitor { NSEvent.removeMonitor(m) }; monitor = nil }

    /// Raccourci au format du catalogue ("shift+cmd+]") à partir du code de touche (indépendant de Maj).
    static func spec(_ e: NSEvent) -> String? {
        let f = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
        var parts: [String] = []
        if f.contains(.control) { parts.append("ctrl") }
        if f.contains(.option) { parts.append("alt") }
        if f.contains(.shift) { parts.append("shift") }
        if f.contains(.command) { parts.append("cmd") }
        let named: [UInt16: String] = [
            126: "up", 125: "down", 123: "left", 124: "right", 36: "enter", 76: "enter", 49: "space", 48: "tab",
            122: "f1", 120: "f2", 99: "f3", 118: "f4", 96: "f5", 97: "f6", 98: "f7", 100: "f8", 101: "f9", 109: "f10",
            33: "[", 30: "]", 24: "=", 27: "-", 43: ",", 47: ".", 44: "/", 41: ";", 39: "'", 42: "\\", 50: "`",
            18: "1", 19: "2", 20: "3", 21: "4", 23: "5", 22: "6", 26: "7", 28: "8", 25: "9", 29: "0",
        ]
        if e.keyCode == 53 { return nil }
        if let n = named[e.keyCode] { parts.append(n) }
        else if let c = e.charactersIgnoringModifiers?.lowercased(), let ch = c.first, ch.isLetter { parts.append(String(ch)) }
        else { return nil }
        return parts.joined(separator: "+")
    }

    static func normalize(_ s: String) -> String {
        let order = ["ctrl", "alt", "shift", "cmd"]
        var parts = s.lowercased().split(separator: "+").map(String.init)
        parts = parts.map { $0 == "option" || $0 == "opt" ? "alt" : ($0 == "command" ? "cmd" : ($0 == "return" ? "enter" : ($0 == "plus" ? "=" : $0))) }
        let mods = order.filter { parts.contains($0) }
        let keys = parts.filter { !order.contains($0) }
        return (mods + keys).joined(separator: "+")
    }

    /// Commande T3 liée à l'évènement, en tenant compte des clauses `when` (la dernière liaison gagne, comme T3).
    func command(for e: NSEvent) -> String? {
        guard let sp = Self.spec(e).map(Self.normalize) else { return nil }
        let ctx = context()
        if let s = scripts().first(where: { $0.keybinding.map { KeybindingCatalog.glyphs(Self.normalize(Self.fromGlyphs($0))) } == KeybindingCatalog.glyphs(sp) }) {
            return "script.\(s.id.uuidString).run"
        }
        let bindings = KeybindingCatalog.load().filter { Self.normalize($0.shortcut) == sp }
        return bindings.last(where: { WhenClause.eval($0.when, ctx) }).map { KeybindingCatalog.baseCommand($0.command) }
    }

    private func route(_ e: NSEvent) -> Bool {
        guard !suspended(), let cmd = command(for: e) else { return false }
        return handle(cmd)
    }

    /// "⌘⇧R" -> "cmd+shift+r".
    static func fromGlyphs(_ g: String) -> String {
        var parts: [String] = []
        var rest = ""
        for ch in g {
            switch ch {
            case "⌃": parts.append("ctrl")
            case "⌥": parts.append("alt")
            case "⇧": parts.append("shift")
            case "⌘": parts.append("cmd")
            case "↩": rest = "enter"
            default: rest.append(ch)
            }
        }
        if !rest.isEmpty { parts.append(rest.lowercased()) }
        return parts.joined(separator: "+")
    }

    /// Toast T3 "Invalid keybindings configuration" si le JSON enregistré est illisible.
    func checkConfiguration() {
        // FONDATION_KEYBINDINGS_INVALID=1 : simule un fichier illisible (preuve du toast sans toucher aux réglages partagés).
        let simulated = ProcessInfo.processInfo.environment["FONDATION_KEYBINDINGS_INVALID"] == "1"
        guard let s = simulated ? "[{" : UserDefaults.standard.string(forKey: Pref.keybindings), !s.isEmpty else { lastInvalid = false; return }
        let ok = (try? JSONDecoder().decode([Keybinding].self, from: Data(s.utf8))) != nil
        if !ok && !lastInvalid {
            let path = KeybindingCatalog.fileURL.path
            ToastCenter.shared.show(.warning, "Invalid keybindings configuration",
                                    description: "The saved keybindings could not be read, so the defaults are in use. Fix \(path) or reset them in Settings.",
                                    action: .init(title: "Open file") {
                                        if !FileManager.default.fileExists(atPath: path) { try? s.write(toFile: path, atomically: true, encoding: .utf8) }
                                        NSWorkspace.shared.open(URL(fileURLWithPath: path))
                                    }, duration: nil)
        }
        lastInvalid = !ok
    }
}

/// Menus de l'app (barre de menus macOS), libellés T3. Les raccourcis T3 passent par `ShellKeyRouter`
/// (ils suivent Settings › Keybindings) ; seuls ⌘, et ⌘Q restent des équivalents de menu natifs.
/// [menus] Design review NAV-3: "Chat" as the UI says, Find in Edit, Health in Go, Model and
/// Autonomy in Chat, Welcome and Keyboard Shortcuts in Help. The Bots menu is `BotsCommands`.
struct FondationCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    private func post(_ c: String) { NotificationCenter.default.post(name: .fondationCommand, object: c) }
    private func glyph(_ id: String) -> String {
        let kb = KeybindingCatalog.load().first { KeybindingCatalog.baseCommand($0.command) == id }
        guard let s = kb?.shortcut, !s.isEmpty else { return "" }
        return "  " + KeybindingCatalog.glyphs(s)
    }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Chat" + glyph("chat.new")) { post("chat.new") }
            Button("New Chat Without Project" + glyph("chat.newWithoutProject")) { post("chat.newWithoutProject") }
            Button("New Local Chat" + glyph("chat.newLocal")) { post("chat.newLocal") }
            Divider()
            Button("Add Project…") { post("addProject") }
            Button("New Bot…") { BotsRouter.shared.request(.newBot, openWindow: openWindow) }
        }
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") { post("settings") }.keyboardShortcut(",", modifiers: .command)
        }
        CommandGroup(replacing: .appTermination) {
            // T3 : maintenir ⌘Q ou appuyer deux fois pour quitter.
            Button("Quit Fondation") { QuitGuard.shared.request() }.keyboardShortcut("q", modifiers: .command)
        }
        CommandGroup(after: .textEditing) {
            Button("Find in Chat" + glyph("chat.find")) { post("chat.find") }
        }
        CommandMenu("Go") {
            Button("Command Palette" + glyph("commandPalette.toggle")) { post("commandPalette.toggle") }
            Button("Go to File" + glyph("filePicker.toggle")) { post("filePicker.toggle") }
            Button("Search Project Contents" + glyph("projectSearch.toggle")) { post("projectSearch.toggle") }
            Divider()
            Button("Back" + glyph("navigation.back")) { post("navigation.back") }
            Button("Forward" + glyph("navigation.forward")) { post("navigation.forward") }
            Button("Previous Chat" + glyph("thread.previous")) { post("thread.previous") }
            Button("Next Chat" + glyph("thread.next")) { post("thread.next") }
            Divider()
            Button("Pull Requests") { post("pullRequests") }
            Button("Issues") { post("issues") }
            Button("Usage" + glyph("usage.open")) { post("usage.open") }
            Button("Health") { post("health") }
        }
        CommandMenu("Chat") {
            Button("Stop") { post("thread.stop") }
            Divider()
            Button("Model…" + glyph("modelPicker.toggle")) { post("modelPicker.toggle") }
            Menu("Autonomy") {
                ForEach(PermissionMode.allCases) { m in
                    Button(m.title) { post("permission:" + m.rawValue) }
                }
            }
            Divider()
            Button("Pin / Unpin" + glyph("thread.pin")) { post("thread.pin") }
            Button("Settle" + glyph("thread.settle")) { post("thread.settle") }
            Button("Rename…") { post("rename") }
            Button("Regenerate Title") { post("thread.regenerateTitle") }
            Button("Archive" + glyph("thread.archive")) { post("thread.archive") }
            Divider()
            Button("Copy Link" + glyph("thread.copyReference")) { post("thread.copyReference") }
            Button("Undo" + glyph("thread.undo")) { post("thread.undo") }
        }
        CommandGroup(after: .sidebar) {
            Button("Toggle Sidebar" + glyph("sidebar.toggle")) { post("sidebar.toggle") }
            Button("Toggle Right Panel" + glyph("rightPanel.toggle")) { post("rightPanel.toggle") }
            Button("Maximize Right Panel" + glyph("rightPanel.toggleMaximized")) { post("rightPanel.toggleMaximized") }
            Button("Toggle Chat Details" + glyph("threadPanel.toggle")) { post("threadPanel.toggle") }
            Divider()
            Button("Changes" + glyph("diff.toggle")) { post("diff.toggle") }
            Button("Terminal" + glyph("terminal.toggle")) { post("terminal.toggle") }
            Button("Preview" + glyph("preview.toggle")) { post("preview.toggle") }
            Button("Reopen Closed Tab" + glyph("view.reopenClosed")) { post("view.reopenClosed") }
            Divider()
            Button("Theme…" + glyph("theme.select")) { post("theme.select") }
            Button("Cycle Appearance" + glyph("appearance.cycle")) { post("appearance.cycle") }
            Button("Theme Editor" + glyph("themeEditor.toggle")) { post("themeEditor.toggle") }
            Divider()
            Button("Focus Next Workspace Area" + glyph("workspace.focusNext")) { post("workspace.focusNext") }
            Button("Focus Previous Workspace Area" + glyph("workspace.focusPrevious")) { post("workspace.focusPrevious") }
        }
        CommandGroup(replacing: .help) {
            // Launch support (MacHelpSupport.swift): help topics, problem report, contact.
            Button("Fondation Help") { post("help.open") }
            Button("Keyboard Shortcuts") { post("keybindingsSettings") }
            Button("Welcome") { post("welcome") }
            Divider()
            Button("Report a Problem…") { post("help.report") }
            Button("Contact Support") { post("help.contact") }
        }
    }
}
