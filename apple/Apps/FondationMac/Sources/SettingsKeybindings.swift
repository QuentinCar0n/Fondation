import AppKit
import FondationKit
import SwiftUI

/// Page Keybindings : copie de `_chat.settings.keybindings`. Liste groupée (Navigation, Threads,
/// Composer, Terminal, Preview & diff, Appearance, Other), recherche, enregistreur de raccourci,
/// éditeur visuel de la clause `when`, menu d'actions (Reset to default / Unassign / Remove),
/// avertissement de conflit. Persistance : `pref.keybindings`, miroir serveur `kv:keybindings`,
/// export `keybindings.json`.
///
/// Avertissement "The browser may claim some shortcuts first..." : utile seulement dans un
/// navigateur web. Fondation est une app native : l'icône n'est donc pas affichée.
struct KeybindingsSettingsPage: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    @Binding var scopeProject: String
    @AppStorage(Pref.keybindings) private var json = ""

    @State private var query = ""
    @State private var recordingId: String?
    @State private var monitor: Any?
    @State private var editingWhen: String?
    /// Ligne ajoutée, pas encore de raccourci.
    @State private var newId: String?
    /// La connexion peut lire mais pas écrire (403 sur l'écriture des raccourcis).
    @State private var readOnly = false

    private var bindings: [Keybinding] {
        guard !json.isEmpty, let list = PrefJSON.decode(json, as: [Keybinding].self) else { return KeybindingCatalog.defaults }
        return KeybindingCatalog.migrate(list) ?? KeybindingCatalog.defaults
    }

    var body: some View {
        SScopeBar(projectId: $scopeProject, projects: store.shell?.projects ?? [], environmentName: "All environments")
        SSection("Keybindings") {
            HStack(spacing: 8) {
                HStack(spacing: 0) {
                    LucideIcon(name: "search", size: 16).foregroundStyle(SettingsColors.muted(scheme).opacity(0.8))
                        .padding(.leading, 9)
                    TextField("", text: $query, prompt: Text("Search keybindings").foregroundColor(SettingsColors.muted(scheme).opacity(0.72)))
                        .textFieldStyle(.plain)
                        .font(SFont.ui(14))
                        .foregroundStyle(SettingsColors.strong(scheme))
                        .padding(.leading, 2)
                        .padding(.trailing, 9)
                        .accessibilityLabel("Search keybindings")
                }
                .frame(height: 32)
                .frame(maxWidth: .infinity)
                .sField()
                .padding(.trailing, 1)
                addMenu
                SButton("", systemImage: "file-braces", height: 32) { openFile() }
                    .accessibilityLabel("Open keybindings.json")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 13)
        }

        let rows = filtered
        let ctx = rowContext
        ForEach(KeybindingCatalog.groupTitles, id: \.id) { g in
            let groupRows = rows.filter { group(of: $0) == g.id }
            if !groupRows.isEmpty {
                SSection(g.title) {
                    // A plain stack on purpose: a lazy one inside the long General page made every
                    // row that scrolled in or out lay the whole page out again. Rows share one
                    // RowContext, so building them stays cheap (design/perf/settings-scroll-2026-12-20.md).
                    // The divider is the one SSection draws between rows.
                    VStack(spacing: 0) {
                        ForEach(Array(groupRows.enumerated()), id: \.element.id) { i, kb in
                            row(kb, ctx)
                            if i < groupRows.count - 1 {
                                Rectangle().fill(SettingsColors.rowDivider(scheme)).frame(height: 0.5)
                                    .padding(.horizontal, FMetrics.hPadding)
                            }
                        }
                    }
                }
            }
        }
        if !store.isConnected || readOnly {
            SMuted(store.isConnected ? "This connection can view keybindings but cannot change them." : "Connect an environment to change keybindings.")
                .padding(.horizontal, 16)
        }
        if rows.isEmpty {
            SSection("Keybindings") { SRow("No keybindings match your search.") }
        }
        Color.clear.frame(height: 1)
            .task { await syncFromServer() }
            .onDisappear { stopRecording() }
    }

    // ── Données ──

    private func group(of kb: Keybinding) -> String {
        KeybindingCatalog.command(kb.command)?.group ?? KeybindingCatalog.group(forCommand: kb.command)
    }

    private func title(_ kb: Keybinding) -> String { KeybindingCatalog.title(for: kb.command) }

    /// Ordre : ordre du catalogue, puis les lignes ajoutées après la commande qu'elles complètent.
    private var ordered: [Keybinding] {
        let rank = Dictionary(KeybindingCatalog.commands.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
        let baseRank = Dictionary(KeybindingCatalog.commands.enumerated().map { ($1.command, $0) }, uniquingKeysWith: { a, _ in a })
        return bindings.enumerated().sorted { a, b in
            let ra = rank[a.element.command] ?? baseRank[KeybindingCatalog.baseCommand(a.element.command)] ?? Int.max
            let rb = rank[b.element.command] ?? baseRank[KeybindingCatalog.baseCommand(b.element.command)] ?? Int.max
            if ra != rb { return ra < rb }
            if ra == Int.max { return title(a.element) < title(b.element) }
            return a.offset < b.offset
        }.map(\.element)
    }

    private var filtered: [Keybinding] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return ordered }
        return ordered.filter { kb in
            [title(kb), kb.command, kb.shortcut, KeybindingCatalog.glyphs(kb.shortcut), kb.when, isCustom(kb) ? "Custom" : "Default"]
                .contains { $0.lowercased().contains(q) }
        }
    }

    private func defaultFor(_ kb: Keybinding) -> KeybindingCommand? {
        KeybindingCatalog.command(kb.command)
    }

    /// Source : `Default` si la ligne correspond exactement à un défaut, sinon `Custom`.
    private func isCustom(_ kb: Keybinding) -> Bool {
        guard let d = defaultFor(kb), kb.id == "default.\(d.id)" else { return true }
        return !(d.defaultShortcut == kb.shortcut && d.defaultWhen == kb.when)
    }

    /// Conflits (`QY`/`jie`) : même raccourci, et clauses compatibles (vide, identiques).
    private func conflicts(_ kb: Keybinding, _ ctx: RowContext) -> [String] {
        guard !kb.shortcut.isEmpty else { return [] }
        let norm = KeybindingCatalog.glyphs(kb.shortcut)
        // Conflit seulement quand la clause `when` est la même (vide = "true"). Les défauts n'en montrent aucun.
        func compatible(_ a: String, _ b: String) -> Bool {
            let n = { (s: String) -> String in
                let t = s.trimmingCharacters(in: .whitespaces)
                if t.isEmpty { return "true" }
                if case .success(let e?) = WhenExpr.parse(t) { return e.text }
                return t
            }
            if n(a) == "false" || n(b) == "false" { return false }
            return n(a) == n(b)
        }
        let labels = (ctx.byGlyph[norm] ?? []).filter { $0.id != kb.id && compatible($0.when, kb.when) }
            .map { title($0) }
        return Array(Set(labels)).sorted()
    }

    private func conflictText(_ labels: [String]) -> String {
        let commands = labels.prefix(3).joined(separator: ", ")
        if labels.count == 1 { return "Conflicts with \(labels[0])." }
        if labels.count > 3 { return "Conflicts with \(commands), and more." }
        return "Conflicts with \(commands)."
    }

    /// Variables que Fondation ne connaît pas.
    private func unknownConditions(_ when: String, _ ctx: RowContext) -> [String] {
        let known = ctx.known
        return WhenExpr.identifiers(when).subtracting(["true", "false"]).filter { !known.contains($0) && !Self.runtimeVariables.contains($0) }.sorted()
    }

    /// Variables fournies par l'app en plus de celles des raccourcis par défaut.
    static let runtimeVariables: Set<String> = ["terminalFocus", "terminalOpen", "previewOpen", "composerEmpty", "isWeb", "isDesktop", "diffOpen", "sidebarFocus", "composerFocus", "threadOpen"]

    // ── Ligne ──

    /// Worked out once per page update and shared by every row: each row used to parse every
    /// binding and catalog condition again when it came into view (Settings scroll profile).
    struct RowContext {
        let known: Set<String>
        let byGlyph: [String: [Keybinding]]
    }

    private var rowContext: RowContext {
        RowContext(
            known: Set(whenVariables),
            byGlyph: Dictionary(grouping: bindings.filter { !$0.shortcut.isEmpty }, by: { KeybindingCatalog.glyphs($0.shortcut) })
        )
    }

    private func row(_ kb: Keybinding, _ ctx: RowContext) -> some View {
        let name = title(kb)
        let custom = isCustom(kb)
        let clash = conflicts(kb, ctx)
        return SHover { hovering in
            HStack(alignment: .center, spacing: 6) {
                VStack(alignment: .leading, spacing: 2) {
                    if newId == kb.id {
                        Text("New keybinding").font(SFont.ui(11, .medium)).foregroundStyle(SettingsColors.muted(scheme))
                    }
                    HStack(spacing: 8) {
                        SText(text: name, size: 14, weight: .medium, lineHeight: 20).foregroundStyle(SettingsColors.strong(scheme))
                        if custom { badge("Custom") }
                    }
                    if kb.shortcut.isEmpty {
                        Text("No keyboard shortcut assigned. Click Unassigned to set one.")
                            .font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                            .frame(height: 24, alignment: .leading)
                    } else {
                        whenLine(kb, name: name)
                    }
                    if !clash.isEmpty {
                        Text(conflictText(clash)).font(SFont.ui(12)).foregroundStyle(FStyle.hex(0xF87171))
                            .help("The most recent matching binding wins when both conditions can apply.")
                    }
                    let unknown = unknownConditions(kb.when, ctx)
                    if !unknown.isEmpty {
                        let conditions = unknown.joined(separator: ", ")
                        Text(unknown.count == 1 ? "Unknown condition: \(unknown[0])" : "Unknown conditions: \(conditions)")
                            .font(SFont.ui(12)).foregroundStyle(FStyle.hex(0xFBBF24))
                            .help("Fondation does not recognize this condition yet. It can still be saved, but it may not match unless the runtime provides it.")
                    }
                }
                Spacer(minLength: 32)
                if newId == kb.id {
                    SIconButton(icon: "x", label: "Cancel new keybinding") { cancelNew(kb) }
                        .help("Cancel")
                } else {
                    actionsMenu(kb, name: name, custom: custom)
                        .opacity(hovering ? 1 : 0)
                }
                Button {
                    if recordingId == kb.id { stopRecording() } else { startRecording(kb.id) }
                } label: {
                    keycaps(kb.shortcut, active: recordingId == kb.id)
                }
                .buttonStyle(.plain)
                .padding(.trailing, -6)
                .accessibilityLabel("Edit shortcut for \(name): \(KeybindingCatalog.glyphs(kb.shortcut))")
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 14)
        }
    }

    private func badge(_ text: String) -> some View {
        Text(text).font(SFont.ui(11, .medium)).foregroundStyle(SettingsColors.muted(scheme))
            .padding(.horizontal, 6)
            .frame(height: 18)
            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(SettingsColors.fieldBorder(scheme), lineWidth: 1))
    }

    private func whenLine(_ kb: Keybinding, name: String) -> some View {
        HStack(spacing: 4) {
            Text("When").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
            Button { editingWhen = kb.id } label: {
                HStack(spacing: 6) {
                    Text(kb.when.isEmpty ? "Always" : kb.when).font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(SettingsColors.strong(scheme)).lineLimit(1)
                    LucideIcon(name: "chevron-down", size: 12).foregroundStyle(SettingsColors.muted(scheme))
                }
                .padding(.horizontal, 5)
                .frame(height: 20)
                .background(editingWhen == kb.id ? SettingsColors.kbd(scheme) : .clear)
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Edit when clause for \(name)")
            .popover(isPresented: Binding(get: { editingWhen == kb.id }, set: { if !$0 { editingWhen = nil } }), arrowEdge: .top) {
                WhenClauseEditor(initial: kb.when, variables: whenVariables) { value in
                    if value != kb.when { update(kb.id) { $0.when = value } }
                }
            }
        }
        .frame(height: 24)
    }

    /// Menu "Actions for …" (`gt`) : Reset to default si la ligne personnalise un défaut,
    /// Unassign sur une ligne par défaut, Remove sur une ligne personnalisée encore assignée.
    private func actionsMenu(_ kb: Keybinding, name: String, custom: Bool) -> some View {
        let d = defaultFor(kb)
        return Menu {
            if custom, let d {
                Button("Reset to default") { update(kb.id) { $0.shortcut = d.defaultShortcut; $0.when = d.defaultWhen } }
            }
            if !custom {
                Button("Unassign", role: .destructive) { update(kb.id) { $0.shortcut = "" } }
            }
            if custom && !kb.shortcut.isEmpty {
                Button("Remove", role: .destructive) { remove(kb) }
            }
        } label: {
            LucideIcon(name: "ellipsis", size: 14).foregroundStyle(SettingsColors.muted(scheme))
                .frame(width: 28, height: 28).contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel("Actions for \(name)")
    }

    /// Touches séparées : ⇧ ⌘ F (kbd 20 px, fond blanc 7 %).
    static func keys(_ shortcut: String) -> [String] {
        let g = KeybindingCatalog.glyphs(shortcut)
        guard !shortcut.isEmpty else { return [] }
        var out: [String] = []
        var rest = Substring(g)
        while let c = rest.first, "⌃⌥⇧⌘".contains(c) { out.append(String(c)); rest = rest.dropFirst() }
        if !rest.isEmpty { out.append(rest == "↩" ? "Enter" : String(rest)) }
        return out
    }

    private func keycaps(_ shortcut: String, active: Bool) -> some View {
        HStack(spacing: 4) {
            if active {
                Text("Press shortcut").font(SFont.ui(12, .medium)).foregroundStyle(SettingsColors.switchOn)
            } else if shortcut.isEmpty {
                Text("Unassigned").font(SFont.ui(12, .medium)).foregroundStyle(SettingsColors.muted(scheme))
            } else {
                ForEach(Array(Self.keys(shortcut).enumerated()), id: \.offset) { _, k in
                    Text(k).font(SFont.ui(12, .medium)).foregroundStyle(SettingsColors.muted(scheme))
                        .padding(.horizontal, 4)
                        .frame(minWidth: 20, minHeight: 20)
                        .background(SettingsColors.kbd(scheme))
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                }
            }
        }
        .padding(.horizontal, 7)
        .frame(height: 28)
        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(active ? SettingsColors.switchOn : .clear, lineWidth: 1))
        .contentShape(Rectangle())
    }

    /// Menu "Add keybinding" : toutes les commandes par ordre alphabétique, avec leur raccourci.
    private var addMenu: some View {
        var seen = Set<String>()
        let unique = KeybindingCatalog.commands.filter { seen.insert($0.command).inserted }.sorted { $0.title < $1.title }
        return Menu {
            ForEach(unique) { c in
                let keys = KeybindingCatalog.commands.filter { $0.command == c.command }.map { KeybindingCatalog.glyphs($0.defaultShortcut) }
                Button("\(c.title)  \(keys.joined(separator: " "))") { add(command: c.id, when: c.defaultWhen) }
            }
            ForEach(KeybindingExtras.unbound, id: \.command) { c in Button(c.title) { add(command: c.command, when: c.when) } }
            let scripts = KeybindingExtras.allScripts()
            if !scripts.isEmpty { Divider() }
            ForEach(scripts) { sc in Button("Run Script: \(sc.name)") { add(command: "script.\(sc.id.uuidString).run", when: "") } }
        } label: {
            HStack(spacing: 6) {
                LucideIcon(name: "plus", size: 16).foregroundStyle(SettingsColors.strong(scheme).opacity(0.8))
                Text("Add keybinding").font(SFont.ui(14, .medium)).foregroundStyle(SettingsColors.strong(scheme))
            }
            .padding(.horizontal, 11)
            .frame(height: 32)
            .sField()
            .contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel("Add keybinding")
    }

    /// Variables proposées par l'éditeur de condition (ordre `Rie`).
    private var whenVariables: [String] {
        let head = ["terminalFocus", "terminalOpen", "previewOpen", "composerEmpty", "isWeb", "isDesktop"]
        var all = Set(head)
        for c in KeybindingCatalog.commands { all.formUnion(WhenExpr.identifiers(c.defaultWhen)) }
        for b in bindings { all.formUnion(WhenExpr.identifiers(b.when)) }
        all.subtract(["true", "false"])
        return head + all.subtracting(head).sorted()
    }

    // ── Persistance ──

    @discardableResult
    private func save(_ list: [Keybinding], removing: Bool = false) -> Bool {
        let previous = json
        json = KeybindingCatalog.encode(list)
        guard writeFile() else {
            json = previous
            _ = ToastCenter.shared.show(.error, removing ? "Unable to remove keybinding" : "Unable to save keybinding",
                                        description: removing ? "The keybinding was not removed." : "The keybinding was not saved.")
            return false
        }
        let data = Data(json.utf8)
        MacKV.write(store, "keybindings", data)
        Task {
            let code = await store.putKVStatus("keybindings", json: data)
            readOnly = code == 403
        }
        return true
    }

    private func cancelNew(_ kb: Keybinding) {
        stopRecording()
        newId = nil
        var list = bindings
        list.removeAll { $0.id == kb.id }
        save(list, removing: true)
    }

    private func update(_ id: String, _ change: (inout Keybinding) -> Void) {
        var list = bindings
        guard let i = list.firstIndex(where: { $0.id == id }) else { return }
        change(&list[i])
        save(list)
    }

    private func remove(_ kb: Keybinding) {
        var list = bindings
        if let d = defaultFor(kb), kb.id == "default.\(d.id)", let i = list.firstIndex(where: { $0.id == kb.id }) {
            list[i].shortcut = d.defaultShortcut
            list[i].when = d.defaultWhen
        } else {
            list.removeAll { $0.id == kb.id }
        }
        save(list, removing: true)
    }

    private func add(command: String, when: String) {
        let kb = Keybinding(command: command, shortcut: "", when: when)
        var list = bindings
        if let last = list.lastIndex(where: { KeybindingCatalog.baseCommand($0.command) == KeybindingCatalog.baseCommand(command) }) {
            list.insert(kb, at: last + 1)
        } else {
            list.append(kb)
        }
        save(list)
        newId = kb.id
        startRecording(kb.id)
    }

    /// Au chargement : un keybindings.json modifié à la main depuis la dernière écriture l'emporte;
    /// sinon le serveur comble un appareil vierge.
    private func syncFromServer() async {
        let url = KeybindingCatalog.fileURL
        let stamp = UserDefaults.standard.double(forKey: "pref.keybindings.fileStamp")
        if let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate?.timeIntervalSince1970,
           mtime > stamp + 1,
           let text = try? String(contentsOf: url, encoding: .utf8),
           let list = PrefJSON.decode(text, as: [Keybinding].self) {
            save(KeybindingCatalog.migrate(list) ?? KeybindingCatalog.defaults)
            return
        }
        if json.isEmpty, let data = await store.fetchKV("keybindings"),
           let list = try? JSONDecoder().decode([Keybinding].self, from: data),
           let migrated = KeybindingCatalog.migrate(list) {
            json = KeybindingCatalog.encode(migrated)
        }
    }

    @discardableResult
    private func writeFile() -> Bool {
        let url = KeybindingCatalog.fileURL
        do { try json.write(to: url, atomically: true, encoding: .utf8) } catch { return false }
        let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate?.timeIntervalSince1970 ?? Date().timeIntervalSince1970
        UserDefaults.standard.set(mtime, forKey: "pref.keybindings.fileStamp")
        return true
    }

    private func openFile() {
        if json.isEmpty { json = KeybindingCatalog.encode(bindings) }
        if !writeFile() || !NSWorkspace.shared.open(KeybindingCatalog.fileURL) {
            _ = ToastCenter.shared.show(.error, "Unable to open keybindings file", description: "The keybindings file was not opened.")
        }
    }

    // ── Enregistrement d'un raccourci ──

    private func startRecording(_ id: String) {
        stopRecording()
        recordingId = id
        EscapeMonitor.recordingShortcut = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 { // Esc annule
                Task { @MainActor in stopRecording() }
                return nil
            }
            if let s = KeybindingCatalog.shortcut(from: event) {
                Task { @MainActor in
                    update(id) { $0.shortcut = s }
                    if newId == id { newId = nil }
                    stopRecording()
                }
                return nil
            }
            return event
        }
    }

    private func stopRecording() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        recordingId = nil
        EscapeMonitor.recordingShortcut = false
    }
}

// ── Clause `when` : arbre, analyse, affichage (copie de `lee`/`YY`/`XY`) ──

indirect enum WhenExpr: Equatable {
    case ident(String)
    case not(WhenExpr)
    case and(WhenExpr, WhenExpr)
    case or(WhenExpr, WhenExpr)

    /// Texte normalisé : `(a && b) && !c`.
    var text: String {
        switch self {
        case .ident(let n): n
        case .not(let e): "!\(e.wrapped)"
        case .and(let l, let r): "\(l.wrapped) && \(r.wrapped)"
        case .or(let l, let r): "\(l.wrapped) || \(r.wrapped)"
        }
    }

    private var wrapped: String {
        switch self {
        case .ident, .not: text
        default: "(\(text))"
        }
    }

    /// Analyse `a && !(b || c)`. Chaîne vide : `nil` sans erreur (Always). Erreur : `.failure`.
    static func parse(_ s: String) -> Result<WhenExpr?, Error> {
        struct ParseError: Error {}
        var tokens: [String] = []
        var i = s.startIndex
        while i < s.endIndex {
            let c = s[i]
            if c.isWhitespace { i = s.index(after: i); continue }
            if c == "(" || c == ")" || c == "!" { tokens.append(String(c)); i = s.index(after: i); continue }
            if c == "&" || c == "|" {
                let n = s.index(after: i)
                guard n < s.endIndex, s[n] == c else { return .failure(ParseError()) }
                tokens.append(String([c, c])); i = s.index(after: n); continue
            }
            if c.isLetter || c.isNumber || c == "_" || c == "." || c == "-" {
                var j = i
                while j < s.endIndex, s[j].isLetter || s[j].isNumber || s[j] == "_" || s[j] == "." || s[j] == "-" { j = s.index(after: j) }
                tokens.append(String(s[i..<j])); i = j; continue
            }
            return .failure(ParseError())
        }
        if tokens.isEmpty { return .success(nil) }
        var p = 0
        func primary() -> WhenExpr? {
            guard p < tokens.count else { return nil }
            let t = tokens[p]
            if t == "!" { p += 1; return primary().map { .not($0) } }
            if t == "(" {
                p += 1
                guard let e = orExpr(), p < tokens.count, tokens[p] == ")" else { return nil }
                p += 1
                return e
            }
            if t == ")" || t == "&&" || t == "||" { return nil }
            p += 1
            return .ident(t)
        }
        func andExpr() -> WhenExpr? {
            guard var l = primary() else { return nil }
            while p < tokens.count, tokens[p] == "&&" { p += 1; guard let r = primary() else { return nil }; l = .and(l, r) }
            return l
        }
        func orExpr() -> WhenExpr? {
            guard var l = andExpr() else { return nil }
            while p < tokens.count, tokens[p] == "||" { p += 1; guard let r = andExpr() else { return nil }; l = .or(l, r) }
            return l
        }
        guard let e = orExpr(), p == tokens.count else { return .failure(ParseError()) }
        return .success(e)
    }

    static func identifiers(_ s: String) -> Set<String> {
        guard case .success(let e?) = parse(s) else { return [] }
        var out = Set<String>()
        func walk(_ e: WhenExpr) {
            switch e {
            case .ident(let n): out.insert(n)
            case .not(let x): walk(x)
            case .and(let l, let r), .or(let l, let r): walk(l); walk(r)
            }
        }
        walk(e)
        return out
    }
}

/// Élément éditable de l'éditeur visuel : condition (avec Not) ou groupe and/or.
struct WhenItem: Identifiable, Equatable {
    var id = UUID()
    var negated = false
    var name = ""                 // condition
    var isGroup = false
    var op = "and"                // groupe
    var children: [WhenItem] = []

    static func from(_ e: WhenExpr) -> WhenItem {
        switch e {
        case .ident(let n): return WhenItem(name: n)
        case .not(let x):
            var item = from(x)
            item.negated.toggle()
            return item
        case .and, .or:
            let op = { if case .and = e { return "and" } else { return "or" } }()
            var flat: [WhenItem] = []
            func collect(_ x: WhenExpr) {
                switch (x, op) {
                case (.and(let l, let r), "and"), (.or(let l, let r), "or"): collect(l); collect(r)
                default: flat.append(from(x))
                }
            }
            collect(e)
            return WhenItem(isGroup: true, op: op, children: flat)
        }
    }

    var expr: WhenExpr? {
        let base: WhenExpr?
        if isGroup {
            let parts = children.compactMap(\.expr)
            guard let first = parts.first else { return nil }
            base = parts.dropFirst().reduce(first) { op == "and" ? .and($0, $1) : .or($0, $1) }
        } else {
            base = name.isEmpty ? nil : .ident(name)
        }
        return negated ? base.map { .not($0) } : base
    }
}

/// Fenêtre "When" : champ d'expression + éditeur visuel (Condition, Group, Not, and/or).
struct WhenClauseEditor: View {
    @Environment(\.colorScheme) private var scheme
    let initial: String
    let variables: [String]
    let onCommit: (String) -> Void

    @State private var text = ""
    @State private var root: WhenItem?
    @State private var invalid = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("When").font(SFont.ui(14, .medium)).foregroundStyle(SettingsColors.strong(scheme))
                Spacer()
                smallButton("Condition", icon: "plus") { addToRoot(WhenItem(name: variables.first ?? "terminalFocus")) }
                smallButton("Group", icon: "plus") { addToRoot(WhenItem(isGroup: true, children: [WhenItem(name: variables.first ?? "terminalFocus")])) }
            }
            VStack(alignment: .leading, spacing: 4) {
                TextField("", text: $text, prompt: Text("Always").foregroundColor(SettingsColors.muted(scheme)))
                    .textFieldStyle(.plain)
                    .font(.system(size: 12, design: .monospaced))
                    .padding(.horizontal, 8)
                    .frame(height: 28)
                    .sField()
                    .accessibilityLabel("When expression")
                    .onChange(of: text) { _, v in
                        switch WhenExpr.parse(v) {
                        case .success(let e):
                            invalid = false
                            let r = e.map(WhenItem.from)
                            if r?.expr != root?.expr { root = r }
                        case .failure:
                            invalid = true
                        }
                    }
                if invalid {
                    Text("Use variables with !, &&, ||, and parentheses.").font(SFont.ui(12)).foregroundStyle(FStyle.hex(0xF87171))
                }
            }
            if invalid {
                Text("Fix the expression above to continue editing visually.").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
            } else if let r = root {
                itemView(r, path: [])
            }
        }
        .padding(16)
        .frame(width: 544, alignment: .leading)
        .onAppear {
            text = initial
            if case .success(let e) = WhenExpr.parse(initial) { root = e.map(WhenItem.from) }
        }
        .onDisappear {
            if !invalid { onCommit(normalized(text)) }
        }
    }

    private func normalized(_ s: String) -> String {
        if case .success(let e) = WhenExpr.parse(s) { return e?.text ?? "" }
        return s
    }

    private func syncText() { text = root?.expr?.text ?? "" }

    private func addToRoot(_ item: WhenItem) {
        if var r = root {
            if r.isGroup && !r.negated { r.children.append(item); root = r } else { root = WhenItem(isGroup: true, children: [r, item]) }
        } else {
            root = item
        }
        syncText()
    }

    private func mutate(_ path: [Int], _ change: (inout WhenItem) -> Void) {
        guard var r = root else { return }
        func go(_ item: inout WhenItem, _ rest: ArraySlice<Int>) {
            guard let i = rest.first else { change(&item); return }
            go(&item.children[i], rest.dropFirst())
        }
        go(&r, path[...])
        root = r
        syncText()
    }

    private func removeAt(_ path: [Int]) {
        guard let last = path.last else { root = nil; syncText(); return }
        mutate(Array(path.dropLast())) { $0.children.remove(at: last) }
    }

    @ViewBuilder
    private func itemView(_ item: WhenItem, path: [Int]) -> some View {
        if item.isGroup {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    notToggle(item.negated, label: "Negate group") { mutate(path) { $0.negated.toggle() } }
                    Menu {
                        Button("and") { mutate(path) { $0.op = "and" } }
                        Button("or") { mutate(path) { $0.op = "or" } }
                    } label: {
                        SDropdownLabel(text: item.op, width: 98)
                    }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                    smallButton("Condition", icon: "plus") { mutate(path) { $0.children.append(WhenItem(name: variables.first ?? "terminalFocus")) } }
                    smallButton("Group", icon: "plus") { mutate(path) { $0.children.append(WhenItem(isGroup: true, children: [WhenItem(name: variables.first ?? "terminalFocus")])) } }
                    Spacer()
                    removeButton(path.isEmpty ? "Clear all conditions" : "Remove group and its conditions") { removeAt(path) }
                }
                ForEach(Array(item.children.enumerated()), id: \.element.id) { i, child in
                    AnyView(itemView(child, path: path + [i]))
                        .padding(.leading, 10)
                }
            }
            .padding(8)
            .background(SettingsColors.kbd(scheme).opacity(0.5))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .sBorder(SettingsColors.fieldBorder(scheme), radius: 8)
        } else {
            HStack(spacing: 6) {
                notToggle(item.negated, label: "Negate \(item.name)") { mutate(path) { $0.negated.toggle() } }
                Menu {
                    ForEach(variables + (variables.contains(item.name) ? [] : [item.name]), id: \.self) { v in
                        Button(v) { mutate(path) { $0.name = v } }
                    }
                } label: {
                    SDropdownLabel(text: item.name, width: 300)
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("Condition")
                Spacer()
                removeButton(path.isEmpty ? "Clear all conditions" : "Remove condition") { removeAt(path) }
            }
            .padding(6)
            .background(SettingsColors.kbd(scheme).opacity(0.5))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    private func notToggle(_ on: Bool, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text("Not").font(SFont.ui(12, .medium)).foregroundStyle(SettingsColors.strong(scheme))
                .padding(.horizontal, 7)
                .frame(height: 24)
                .background(on ? SettingsColors.switchOn.opacity(0.35) : SettingsColors.kbd(scheme))
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityValue(on ? "on" : "off")
    }

    private func smallButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                LucideIcon(name: icon, size: 13).foregroundStyle(SettingsColors.muted(scheme))
                Text(title).font(SFont.ui(12, .medium)).foregroundStyle(SettingsColors.strong(scheme))
            }
            .padding(.horizontal, 7)
            .frame(height: 26)
            .sField(radius: 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }

    private func removeButton(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            LucideIcon(name: "minus", size: 14).foregroundStyle(SettingsColors.muted(scheme))
                .frame(width: 24, height: 24).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}
