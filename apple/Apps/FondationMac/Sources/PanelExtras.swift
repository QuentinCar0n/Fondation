import AppKit
import SwiftUI
import FondationKit

/// Bouton "Close <onglet>" des onglets du panneau droit (T3 panel-tab-close-button) :
/// toujours présent pour l'accessibilité, visible au survol comme dans T3.
struct PanelTabCloseButton: View {
    @Environment(\.colorScheme) private var scheme
    let title: String
    var visible: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark").font(.system(size: 8, weight: .semibold))
                .foregroundStyle(T3.fgMuted(scheme))
                .frame(width: 14, height: 14)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(visible ? 1 : 0.011)
        .help("Close \(title)")
        .accessibilityLabel("Close \(title)")
    }
}

/// Menu contextuel de la ligne machine de la carte Environment : "Copy full path" (T3), "Open in Finder".
struct EnvCardPathMenu: View {
    let path: String?
    var body: some View {
        if let path {
            Button("Copy full path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(path, forType: .string)
            }
            Button("Open in Finder") { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
        }
    }
}

// MARK: - Carte "Thread details" : blocs, visibilité, ordre (T3 threadDetailsItems.ts)

/// Éléments du menu "Choose what to show" (T3 `n` : id, libellé, visible par défaut).
enum ThreadDetailsItem: String, CaseIterable, Identifiable {
    case environment, openIn, scripts, branch, gitActions, changes, servers, automations, lineage, sideChats, tasks, usage, context, machineLoad
    var id: String { rawValue }
    var label: String {
        switch self {
        case .environment: return "Environment and worktree"
        case .openIn: return "Open in editor"
        case .scripts: return "Project scripts"
        case .branch: return "Branch and pull request"
        case .gitActions: return "Git actions"
        case .changes: return "Changes"
        case .servers: return "Servers"
        case .automations: return "Automations"
        case .lineage: return "Lineage"
        case .sideChats: return "Side chats"
        case .tasks: return "Agent tasks"
        case .usage: return "Usage limits"
        case .context: return "Context window"
        case .machineLoad: return "Machine load"
        }
    }
    var defaultVisible: Bool {
        switch self {
        case .tasks, .usage, .context, .machineLoad: return false
        default: return true
        }
    }
}

/// Blocs ordonnables de la carte (T3 `s` : id, groupe, libellé du poignée "Move <label>").
enum ThreadDetailsBlock: String, CaseIterable, Identifiable {
    case environment, openIn, scripts, branch, git, repositories, servers, automations, relationships, tasks, usage, context, machineLoad
    var id: String { rawValue }
    var group: String? {
        switch self {
        case .environment, .openIn, .scripts: return "workspace"
        case .branch, .git, .repositories: return "versionControl"
        default: return nil
        }
    }
    var label: String {
        switch self {
        case .environment: return "Environment and worktree"
        case .openIn: return "Open in editor"
        case .scripts: return "Project scripts"
        case .branch: return "Branch and pull request"
        case .git: return "Git actions"
        case .repositories: return "Repositories"
        case .servers: return "Servers"
        case .automations: return "Automations"
        case .relationships: return "Lineage and side chats"
        case .tasks: return "Agent tasks"
        case .usage: return "Usage limits"
        case .context: return "Context window"
        case .machineLoad: return "Machine load"
        }
    }
}

/// Préférences de la carte, en UserDefaults (clés "pref.threadDetails.items" / ".order", CSV).
enum ThreadDetailsLayout {
    static let itemsKey = "pref.threadDetails.items"
    static let orderKey = "pref.threadDetails.order"

    /// CSV "id=1,id=0" : seules les valeurs qui diffèrent du défaut sont gardées (comme T3).
    static func overrides(_ csv: String) -> [String: Bool] {
        var out: [String: Bool] = [:]
        for part in csv.split(separator: ",") {
            let kv = part.split(separator: "=")
            if kv.count == 2 { out[String(kv[0])] = kv[1] == "1" }
        }
        return out
    }
    static func isVisible(_ item: ThreadDetailsItem, csv: String) -> Bool {
        if ProcessInfo.processInfo.environment["FONDATION_TD_ALL"] == "1", csv.isEmpty { return true }
        return overrides(csv)[item.rawValue] ?? item.defaultVisible
    }
    static func toggled(_ item: ThreadDetailsItem, csv: String) -> String {
        var o = overrides(csv)
        let next = !isVisible(item, csv: csv)
        if next == item.defaultVisible { o[item.rawValue] = nil } else { o[item.rawValue] = next }
        return o.keys.sorted().map { "\($0)=\(o[$0]! ? 1 : 0)" }.joined(separator: ",")
    }
    /// Ordre effectif : ordre enregistré, blocs manquants réinsérés après leur prédécesseur (T3 `l`).
    static func order(_ csv: String) -> [ThreadDetailsBlock] {
        let all = ThreadDetailsBlock.allCases
        var t: [ThreadDetailsBlock] = []
        for s in csv.split(separator: ",") { if let b = ThreadDetailsBlock(rawValue: String(s)), !t.contains(b) { t.append(b) } }
        for (n, b) in all.enumerated() where !t.contains(b) {
            if n == 0 { t.insert(b, at: 0) } else if let i = t.firstIndex(of: all[n - 1]) { t.insert(b, at: i + 1) } else { t.append(b) }
        }
        return t
    }
    /// Déplace `block` d'un cran (delta -1 / +1) ; renvoie "" si l'ordre redevient celui par défaut.
    static func moved(_ block: ThreadDetailsBlock, by delta: Int, csv: String) -> String {
        var o = order(csv)
        guard let i = o.firstIndex(of: block) else { return csv }
        let j = max(0, min(o.count - 1, i + delta))
        o.remove(at: i); o.insert(block, at: j)
        return o == ThreadDetailsBlock.allCases ? "" : o.map(\.rawValue).joined(separator: ",")
    }
    static func movedBefore(_ block: ThreadDetailsBlock, target: ThreadDetailsBlock, csv: String) -> String {
        var o = order(csv)
        guard block != target, let i = o.firstIndex(of: block) else { return csv }
        o.remove(at: i)
        let j = o.firstIndex(of: target) ?? o.count
        o.insert(block, at: j)
        return o == ThreadDetailsBlock.allCases ? "" : o.map(\.rawValue).joined(separator: ",")
    }
    static func isDefault(items: String, order: String) -> Bool { overrides(items).isEmpty && order.isEmpty }
}

/// Menu contextuel de la carte (T3 ThreadDetailsItemsMenu) : "Show in thread details", cases à cocher, Reset to default.
struct ThreadDetailsChooseMenu: View {
    @Binding var itemsCSV: String
    @Binding var orderCSV: String
    var body: some View {
        Section("Show in thread details") {
            ForEach(ThreadDetailsItem.allCases) { item in
                Toggle(item.label, isOn: Binding(get: { ThreadDetailsLayout.isVisible(item, csv: itemsCSV) },
                                                 set: { _ in itemsCSV = ThreadDetailsLayout.toggled(item, csv: itemsCSV) }))
            }
        }
        Divider()
        Button("Reset to default") { itemsCSV = ""; orderCSV = "" }
    }
}

/// Poignée "Move <bloc>" (T3 drag handle) : glisser pour réordonner, ou menu clavier Move up / Move down.
struct ThreadDetailsMoveHandle: View {
    @Environment(\.colorScheme) private var scheme
    let block: ThreadDetailsBlock
    @Binding var orderCSV: String
    var visible: Bool
    var body: some View {
        Menu {
            Button("Move up") { withAnimation(.snappy) { orderCSV = ThreadDetailsLayout.moved(block, by: -1, csv: orderCSV) } }
            Button("Move down") { withAnimation(.snappy) { orderCSV = ThreadDetailsLayout.moved(block, by: 1, csv: orderCSV) } }
        } label: {
            T3Icon(name: .grip, size: 10, color: T3.fgMuted(scheme))
                .frame(width: 10, height: 32)
                .contentShape(Rectangle())
        }
        // `.borderlessButton` ne dessine que Text/Image : un label T3Icon (tracé) restait invisible.
        .menuStyle(.button).buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .opacity(visible ? 1 : 0.011)
        .help("Move \(block.label)")
        .accessibilityLabel("Move \(block.label)")
        .onDrag { NSItemProvider(object: block.rawValue as NSString) }
    }
}

/// Dépose d'une poignée sur un bloc : le bloc glissé passe avant la cible.
struct ThreadDetailsDropDelegate: DropDelegate {
    let target: ThreadDetailsBlock
    @Binding var orderCSV: String
    func performDrop(info: DropInfo) -> Bool {
        guard let p = info.itemProviders(for: [.text]).first else { return false }
        _ = p.loadObject(ofClass: NSString.self) { obj, _ in
            guard let s = obj as? String, let b = ThreadDetailsBlock(rawValue: s) else { return }
            DispatchQueue.main.async { withAnimation(.snappy) { orderCSV = ThreadDetailsLayout.movedBefore(b, target: target, csv: orderCSV) } }
        }
        return true
    }
}

/// Ligne de la carte (même gabarit que `envRow` : 32 pt, marge 10, icône 18, texte 13/500).
struct EnvCardRow<Icon: View, Trailing: View>: View {
    @Environment(\.colorScheme) private var scheme
    let title: String
    var detail: String? = nil
    var axLabel: String? = nil
    @ViewBuilder let icon: () -> Icon
    @ViewBuilder let trailing: () -> Trailing
    var action: () -> Void = {}
    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                icon().frame(width: 18, height: 18)
                HStack(spacing: 6) {
                    Text(title).foregroundStyle(T3.controlFg(scheme)).lineLimit(1)
                    if let detail { Text(detail).foregroundStyle(T3.fgMuted(scheme)).lineLimit(1) }
                }
                .font(.system(size: 13, weight: .medium))
                Spacer(minLength: 6)
                trailing()
            }
            .padding(.leading, 10)
            .padding(.trailing, 8)
            .frame(minHeight: 32)
            .contentShape(Rectangle())
        }
        .buttonStyle(T3RowButtonStyle())
        .accessibilityLabel(axLabel ?? title)
    }
}

struct EnvGlyph: View {
    @Environment(\.colorScheme) private var scheme
    let system: String
    var size: CGFloat = 13
    var body: some View {
        Image(systemName: system).font(.system(size: size, weight: .regular)).foregroundStyle(T3.fgMuted(scheme))
    }
}

/// Titre de section de la carte (Servers, Automations, Lineage…) : 12 px gris, action à droite.
struct EnvSectionHeader<Trailing: View>: View {
    @Environment(\.colorScheme) private var scheme
    let title: String
    @ViewBuilder var trailing: () -> Trailing
    var body: some View {
        HStack {
            Text(title).font(.system(size: 12, weight: .medium)).foregroundStyle(T3.fgMuted(scheme))
            Spacer()
            trailing()
        }
        .padding(.horizontal, 10)
        .frame(height: 26)
        .accessibilityElement(children: .contain)
    }
}

// MARK: Environment and worktree

/// Menu "Run on" de la ligne machine (T3 BranchToolbarEnvironmentSelector + Workspace mode).
struct EnvRunOnMenu: View {
    @Environment(\.colorScheme) private var scheme
    let machine: String
    let peers: [String]
    var isDraft: Bool
    @Binding var useWorktree: Bool
    var worktreePath: String?
    var previous: PreviousWorktreeCandidate? = nil
    var onAddMachine: () -> Void
    @State private var choice = PreviousWorktreeChoice.shared
    @AppStorage("pref.threadDetails.autoBalance") private var autoBalance = false
    var body: some View {
        Menu {
            Section("Run on") {
                Toggle(machine, isOn: Binding(get: { !autoBalance }, set: { if $0 { autoBalance = false } }))
                ForEach(peers, id: \.self) { p in Button(p) {}.disabled(true) }
                Toggle("Auto balance", isOn: $autoBalance)
                Button("Add to another machine") { onAddMachine() }
            }
            // T3 : section "Workspace" (radio local / worktree / previous-worktree), verrouillée hors brouillon.
            Section("Workspace") {
                Toggle(worktreePath == nil ? "Current checkout" : "Current worktree",
                       isOn: Binding(get: { !useWorktree && choice.picked == nil }, set: { if $0 { useWorktree = false; choice.picked = nil } }))
                    .disabled(!isDraft)
                Toggle("New worktree", isOn: Binding(get: { useWorktree && choice.picked == nil }, set: { if $0 { useWorktree = true; choice.picked = nil } }))
                    .disabled(!isDraft)
                if isDraft, let p = previous {
                    Toggle(isOn: Binding(get: { choice.picked == p }, set: { if $0 { useWorktree = false; choice.picked = p } })) {
                        Text("Previous worktree")
                        Text(p.branch)
                    }
                }
            }
        } label: {
            // 32 pt comme les autres chevrons de la carte : alignés sur la même colonne.
            T3Icon(name: .chevronDown, size: 16, color: T3.fgMuted(scheme)).frame(width: 32, height: 32).contentShape(Rectangle())
        }
        // `.borderlessButton` ne dessine que Text/Image : le chevron T3Icon (tracé) restait invisible.
        .menuStyle(.button).buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Run on")
        .accessibilityLabel("Run on")
    }
}

// MARK: Project scripts

/// Bouton "Script actions" (T3 ProjectScriptsControl) : chaque script, Edit <nom>, Add project action…, Import.
struct EnvScriptActionsMenu: View {
    @Environment(\.colorScheme) private var scheme
    let scripts: [ProjectScript]
    let importable: [ProjectScript]
    let onRun: (ProjectScript) -> Void
    let onEdit: (ProjectScript) -> Void
    let onAdd: () -> Void
    let onImport: (ProjectScript) -> Void
    var body: some View {
        Menu {
            Section("Project actions") {
                ForEach(scripts) { s in Button(s.name) { onRun(s) } }
            }
            Section {
                ForEach(scripts) { s in Button("Edit \(s.name)") { onEdit(s) } }
                Button("Add project action…") { onAdd() }
            }
            if !importable.isEmpty {
                Section("t3.json") {
                    ForEach(importable) { s in Button("Import \(s.name)") { onImport(s) } }
                }
            }
        } label: {
            T3Icon(name: .chevronDown, size: 16, color: T3.fgMuted(scheme)).frame(width: 32, height: 32).contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Script actions")
        .accessibilityLabel("Script actions")
    }

    /// Actions importables d'un `t3.json` à la racine du projet (format T3 : { "scripts": [ { name, command } ] }).
    static func importable(root: String?, existing: [ProjectScript]) -> [ProjectScript] {
        guard let root, let data = FileManager.default.contents(atPath: (root as NSString).appendingPathComponent("t3.json")),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        let list = (obj["scripts"] as? [[String: Any]]) ?? (obj["actions"] as? [[String: Any]]) ?? []
        let have = Set(existing.map(\.name))
        return list.compactMap { d in
            guard let n = d["name"] as? String, let c = d["command"] as? String, !have.contains(n) else { return nil }
            return ProjectScript(name: n, keybinding: d["keybinding"] as? String, command: c, previewURL: d["previewUrl"] as? String)
        }
    }
}

// MARK: Issue rows (Branch and pull request)

/// Issues liées au thread (clé "fondation.linkedIssues.<thread>", partagée avec Linked items).
enum ThreadLinkedIssues {
    static func key(_ threadId: String) -> String { "fondation.linkedIssues.\(threadId)" }
    static func numbers(_ threadId: String) -> [UInt64] {
        (UserDefaults.standard.array(forKey: key(threadId)) as? [NSNumber])?.map(\.uint64Value) ?? []
    }
    static func set(_ threadId: String, _ nums: [UInt64]) {
        UserDefaults.standard.set(nums.map { NSNumber(value: $0) }, forKey: key(threadId))
    }
}

// MARK: Servers

struct EnvServersBlock: View {
    @Environment(\.colorScheme) private var scheme
    let servers: [LocalServer]
    let onPreview: (LocalServer) -> Void
    /// T3 (ThreadRouteView) : 4 serveurs visibles, "Show N more" ajoute 4 lignes, "Show less" revient à 4.
    static let cap = 4
    @State private var shown = EnvServersBlock.cap
    /// Test de parité : FONDATION_FAKE_SERVERS=N ajoute N serveurs factices (ports 49001…).
    private var all: [LocalServer] {
        let n = Int(ProcessInfo.processInfo.environment["FONDATION_FAKE_SERVERS"] ?? "") ?? 0
        return servers + (0..<n).map { LocalServer(name: "Server \($0 + 1)", port: 49001 + $0) }
    }
    var body: some View {
        let all = all
        if !all.isEmpty {
            let remaining = all.count - shown
            VStack(spacing: 0) {
                EnvSectionHeader(title: "Servers") { EmptyView() }
                ForEach(Array(all.prefix(shown))) { s in
                    HStack(spacing: 0) {
                        EnvCardRow(title: s.name, detail: "localhost:\(s.port)", axLabel: "Open preview \(s.label)") {
                            Circle().fill(Color.green).frame(width: 6, height: 6)
                        } trailing: { EmptyView() } action: {
                            // T3 : clic = panneau navigateur, ⌘-clic = navigateur du Mac.
                            if NSEvent.modifierFlags.contains(.command), let u = URL(string: s.url) { NSWorkspace.shared.open(u) } else { onPreview(s) }
                        }
                        .help("Open in the browser panel. ⌘-click for your browser.")
                        Button { if let u = URL(string: s.url) { NSWorkspace.shared.open(u) } } label: {
                            EnvGlyph(system: "arrow.up.right.square").frame(width: 28, height: 32).contentShape(Rectangle())
                        }
                        .buttonStyle(T3RowButtonStyle())
                        .help("Open in browser")
                        .accessibilityLabel("Open in browser")
                    }
                }
                if all.count > Self.cap {
                    let title = remaining > 0 ? "Show \(min(remaining, Self.cap)) more" : "Show less"
                    EnvCardRow(title: title, axLabel: title) {
                        T3Icon(name: remaining > 0 ? .chevronDown : .chevronUp, size: 14, color: T3.fgMuted(scheme))
                    } trailing: { EmptyView() } action: {
                        shown = remaining > 0 ? shown + Self.cap : Self.cap
                    }
                }
            }
        }
    }
}

// MARK: Automations

struct EnvAutomationsBlock: View {
    @Environment(\.colorScheme) private var scheme
    let tasks: [ScheduledTask]
    let onRunNow: (ScheduledTask) -> Void
    let onToggle: (ScheduledTask) -> Void
    let onManage: () -> Void
    var body: some View {
        if !tasks.isEmpty {
            VStack(spacing: 0) {
                EnvSectionHeader(title: "Automations") {
                    Button(action: onManage) { EnvGlyph(system: "gearshape", size: 12).frame(width: 22, height: 22).contentShape(Rectangle()) }
                        .buttonStyle(T3RowButtonStyle())
                        .help("Manage scheduled tasks")
                        .accessibilityLabel("Manage scheduled tasks")
                }
                ForEach(tasks) { t in
                    HStack(spacing: 2) {
                        EnvCardRow(title: t.title, detail: t.enabled ? nil : "Paused", axLabel: "Edit \(t.title)") {
                            EnvGlyph(system: "clock")
                        } trailing: { EmptyView() } action: { onManage() }
                        .help("Edit automation")
                        Button { onToggle(t) } label: {
                            EnvGlyph(system: t.enabled ? "pause" : "play", size: 11).frame(width: 24, height: 32).contentShape(Rectangle())
                        }
                        .buttonStyle(T3RowButtonStyle())
                        .help(t.enabled ? "Pause \(t.title)" : "Resume \(t.title)")
                        .accessibilityLabel(t.enabled ? "Pause \(t.title)" : "Resume \(t.title)")
                        Button { onRunNow(t) } label: {
                            EnvGlyph(system: "bolt", size: 11).frame(width: 24, height: 32).contentShape(Rectangle())
                        }
                        .buttonStyle(T3RowButtonStyle())
                        .help("Run \(t.title) now")
                        .accessibilityLabel("Run \(t.title) now")
                    }
                }
            }
        }
    }
}

// MARK: Lineage and side chats

struct EnvLineageBlock: View {
    @Environment(\.colorScheme) private var scheme
    let parent: ThreadSummary?
    let children: [ThreadSummary]
    let showLineage: Bool
    let showSideChats: Bool
    let onOpen: (ThreadSummary) -> Void
    let onStop: (ThreadSummary) -> Void
    @State private var expanded = true
    private var subagents: [ThreadSummary] { children.filter { $0.isSideChat != true } }
    private var sideChats: [ThreadSummary] { children.filter { $0.isSideChat == true } }
    var body: some View {
        let showParent = showLineage && parent != nil
        let subs = showLineage ? subagents : []
        let chats = showSideChats ? sideChats : []
        if showParent || !subs.isEmpty || !chats.isEmpty {
            VStack(spacing: 0) {
                EnvSectionHeader(title: "Lineage") { EmptyView() }
                if showParent, let p = parent {
                    EnvCardRow(title: p.title, detail: "Parent", axLabel: "Open parent thread in this chat") {
                        EnvGlyph(system: "arrow.turn.left.up")
                    } trailing: { EmptyView() } action: { onOpen(p) }
                }
                if !subs.isEmpty {
                    EnvCardRow(title: "Subagents", axLabel: (expanded ? "Collapse subagents, " : "Expand subagents, ") + SubagentStatus.runningCount(subs)) {
                        T3Icon(name: .bot, size: 16, color: T3.fgMuted(scheme))
                    } trailing: {
                        HStack(spacing: 8) {
                            Text("\(subs.count)").font(.system(size: 12, weight: .medium)).foregroundStyle(T3.fgMuted(scheme))
                            T3Icon(name: expanded ? .chevronDown : .chevronRight, size: 14, color: T3.fgMuted(scheme))
                        }
                    } action: { expanded.toggle() }
                    if expanded {
                        ForEach(subs) { c in
                            HStack(spacing: 0) {
                                EnvCardRow(title: c.title, axLabel: "Open subagent \(c.title)") {
                                    EnvGlyph(system: "arrow.turn.down.right", size: 11)
                                } trailing: {
                                    // T3 : statut du sous-agent ("Working 4m", "Idle · resumable"), lu "<model> subagent: <status>".
                                    TimelineView(.periodic(from: .now, by: 30)) { ctx in
                                        Text(SubagentStatus.label(c, now: ctx.date)).font(.system(size: 11)).foregroundStyle(T3.fgMuted(scheme))
                                            .accessibilityLabel(SubagentStatus.accessibility(c, now: ctx.date))
                                    }
                                } action: { onOpen(c) }
                                if c.runState.isWorking {
                                    Button { onStop(c) } label: { EnvGlyph(system: "stop.circle", size: 12).frame(width: 24, height: 32).contentShape(Rectangle()) }
                                        .buttonStyle(T3RowButtonStyle())
                                        .help("Stop subagent")
                                        .accessibilityLabel("Stop subagent")
                                }
                            }
                        }
                    }
                }
                if !chats.isEmpty {
                    // T3 ThreadRelationshipsControl : « Side chats », ou « Side chats · N running ».
                    let running = chats.filter { $0.runState.isWorking }.count
                    let title = running > 0 ? "Side chats · \(running) running" : "Side chats"
                    EnvCardRow(title: title, axLabel: title) {
                        T3Icon(name: .messages, size: 16, color: T3.fgMuted(scheme))
                    } trailing: {
                        Text("\(chats.count)").font(.system(size: 12, weight: .medium)).foregroundStyle(T3.fgMuted(scheme))
                    } action: {}
                }
                ForEach(chats) { c in
                    EnvCardRow(title: c.title, axLabel: "Open side chat \(c.title)") {
                        T3Icon(name: .messages, size: 15, color: T3.fgMuted(scheme))
                    } trailing: { ThreadStatusLabel(thread: c) } action: { onOpen(c) }
                }
            }
        }
    }
}

// MARK: Agent tasks

struct EnvAgentTasksBlock: View {
    @Environment(\.colorScheme) private var scheme
    let entries: [TodoEntryDTO]
    @State private var expanded = ProcessInfo.processInfo.environment["FONDATION_ENV_TASKS_OPEN"] == "1"
    @State private var showAll = false
    private static let cap = 5
    var body: some View {
        let done = entries.filter { $0.status == "completed" }.count
        VStack(spacing: 0) {
            EnvCardRow(title: "Tasks", detail: entries.isEmpty ? nil : (done == entries.count ? "All done" : "\(done) of \(entries.count)"),
                       axLabel: (expanded ? "Collapse tasks, " : "Expand tasks, ") + "\(done) of \(entries.count) completed") {
                EnvGlyph(system: "checklist")
            } trailing: {
                T3Icon(name: expanded ? .chevronDown : .chevronRight, size: 14, color: T3.fgMuted(scheme))
            } action: { expanded.toggle() }
            if expanded {
                if entries.isEmpty {
                    Text("No tasks yet").font(.system(size: 12)).foregroundStyle(T3.fgMuted(scheme))
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 36).frame(height: 26)
                }
                ForEach(Array((showAll ? entries : Array(entries.prefix(Self.cap))).enumerated()), id: \.offset) { _, e in
                    HStack(spacing: 8) {
                        Image(systemName: e.status == "completed" ? "checkmark.circle.fill" : (e.status == "in_progress" ? "circle.dotted" : "circle"))
                            .font(.system(size: 11)).foregroundStyle(e.status == "completed" ? T3.done : T3.fgMuted(scheme))
                        Text(e.title).font(.system(size: 12)).foregroundStyle(T3.controlFg(scheme)).lineLimit(1)
                        Spacer()
                        Text(Self.statusLabel(e.status)).font(.system(size: 11)).foregroundStyle(T3.fgMuted(scheme))
                    }
                    .padding(.leading, 14).padding(.trailing, 8).frame(height: 24)
                }
                if entries.count > Self.cap {
                    EnvCardRow(title: showAll ? "Show less" : "Show \(min(entries.count - Self.cap, 50)) more") {
                        EnvGlyph(system: showAll ? "chevron.up" : "chevron.down", size: 11)
                    } trailing: { EmptyView() } action: { showAll.toggle() }
                }
            }
        }
    }
    static func statusLabel(_ s: String) -> String {
        switch s { case "completed": return "Completed"; case "in_progress": return "Running"; default: return "Pending" }
    }
}

// MARK: Usage limits / Context window

struct EnvUsageBlock: View {
    @Environment(\.colorScheme) private var scheme
    let title: String
    let detail: String
    let fill: Double?
    let onOpen: () -> Void
    var body: some View {
        Button(action: onOpen) {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(title).font(.system(size: 13, weight: .medium)).foregroundStyle(T3.controlFg(scheme))
                    Spacer()
                    Text(detail).font(.system(size: 12)).foregroundStyle(T3.fgMuted(scheme))
                }
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(T3.fg(scheme).opacity(0.08))
                        Capsule().fill(T3.fg(scheme).opacity(0.45)).frame(width: g.size.width * CGFloat(min(1, max(0, fill ?? 0))))
                    }
                }
                .frame(height: 4)
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(T3RowButtonStyle())
        .help("Open usage")
        .accessibilityLabel("\(title), \(detail). Open usage")
    }
}

// MARK: Machine load

struct MachineLoadSample: Equatable {
    var cpu: Double?
    var cpuCount: Int
    var memUsed: UInt64
    var memTotal: UInt64
    var diskFree: UInt64
    var diskTotal: UInt64
}

@MainActor
enum MachineLoadProbe {
    private static var lastTicks: (busy: UInt64, total: UInt64)?

    static func sample() -> MachineLoadSample {
        var cpu: Double?
        var count: mach_msg_type_number_t = 0
        var info: processor_info_array_t?
        var n: natural_t = 0
        if host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &n, &info, &count) == KERN_SUCCESS, let info {
            var busy: UInt64 = 0, total: UInt64 = 0
            for i in 0..<Int(n) {
                let base = Int(CPU_STATE_MAX) * i
                let u = UInt64(info[base + Int(CPU_STATE_USER)]), s = UInt64(info[base + Int(CPU_STATE_SYSTEM)])
                let idle = UInt64(info[base + Int(CPU_STATE_IDLE)]), nice = UInt64(info[base + Int(CPU_STATE_NICE)])
                busy += u + s + nice; total += u + s + nice + idle
            }
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), vm_size_t(Int(count) * MemoryLayout<integer_t>.stride))
            if let l = lastTicks, total > l.total { cpu = Double(busy - l.busy) / Double(total - l.total) }
            lastTicks = (busy, total)
        }
        var stats = vm_statistics64()
        var sz = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let total = ProcessInfo.processInfo.physicalMemory
        var used: UInt64 = 0
        let r = withUnsafeMutablePointer(to: &stats) { p in p.withMemoryRebound(to: integer_t.self, capacity: Int(sz)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &sz) } }
        if r == KERN_SUCCESS {
            let page = UInt64(getpagesize())
            used = (UInt64(stats.active_count) + UInt64(stats.wire_count) + UInt64(stats.compressor_page_count)) * page
        }
        let vals = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey])
        return MachineLoadSample(cpu: cpu, cpuCount: ProcessInfo.processInfo.activeProcessorCount, memUsed: used, memTotal: total,
                                 diskFree: UInt64(vals?.volumeAvailableCapacityForImportantUsage ?? 0), diskTotal: UInt64(vals?.volumeTotalCapacity ?? 0))
    }
}

struct EnvMachineLoadBlock: View {
    @Environment(\.colorScheme) private var scheme
    @State private var s: MachineLoadSample?
    private func gb(_ b: UInt64) -> String { ByteCountFormatter.string(fromByteCount: Int64(b), countStyle: .memory) }
    var body: some View {
        VStack(spacing: 2) {
            EnvSectionHeader(title: "Machine load") { EmptyView() }
            if let s {
                let cpuHot = (s.cpu ?? 0) > 0.9
                let memHot = s.memTotal > 0 && Double(s.memUsed) / Double(s.memTotal) > 0.9
                meter("CPU", value: s.cpu.map { "\(Int(($0 * 100).rounded()))%" } ?? "Unavailable", fill: s.cpu,
                      note: cpuHot ? "Work waits for a free CPU or for the disk, so agents run slowly." : "\(s.cpuCount) CPUs", hot: cpuHot)
                meter("Memory", value: "\(gb(s.memUsed)) of \(gb(s.memTotal)) used, \(gb(s.memTotal > s.memUsed ? s.memTotal - s.memUsed : 0)) free",
                      fill: s.memTotal > 0 ? Double(s.memUsed) / Double(s.memTotal) : nil,
                      note: memHot ? "Agents keep waiting while the system frees up memory." : nil, hot: memHot)
                meter("Disk", value: "\(gb(s.diskFree)) available", fill: s.diskTotal > 0 ? 1 - Double(s.diskFree) / Double(s.diskTotal) : nil, note: nil, hot: false)
            }
        }
        .padding(.bottom, 4)
        .task {
            _ = MachineLoadProbe.sample()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                s = MachineLoadProbe.sample()
                try? await Task.sleep(for: .seconds(4))
            }
        }
    }
    private func meter(_ label: String, value: String, fill: Double?, note: String?, hot: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(label).font(.system(size: 12, weight: .medium)).foregroundStyle(T3.controlFg(scheme))
                Spacer()
                Text(value).font(.system(size: 11)).foregroundStyle(hot ? Color.orange : T3.fgMuted(scheme)).lineLimit(1)
            }
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(T3.fg(scheme).opacity(0.08))
                    Capsule().fill(hot ? Color.orange : T3.fg(scheme).opacity(0.45)).frame(width: g.size.width * CGFloat(min(1, max(0, fill ?? 0))))
                }
            }
            .frame(height: 3)
            if let note { Text(note).font(.system(size: 11)).foregroundStyle(T3.fgMuted(scheme)).lineLimit(2) }
        }
        .padding(.horizontal, 10).padding(.vertical, 3)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(label): \(value)")
    }
}

// MARK: Repositories

/// Dépôts supplémentaires d'un thread (T3 ThreadRepositorySections), clé "fondation.threadRepos.<thread>".
enum ThreadRepositories {
    static func key(_ id: String) -> String { "fondation.threadRepos.\(id)" }
    static func list(_ id: String) -> [String] { UserDefaults.standard.stringArray(forKey: key(id)) ?? [] }
    static func set(_ id: String, _ v: [String]) { UserDefaults.standard.set(v, forKey: key(id)) }
    /// Branche courante ("Detached HEAD" si aucune) lue dans .git/HEAD, sans lancer git.
    static func branch(_ path: String) -> String {
        guard let head = try? String(contentsOfFile: (path as NSString).appendingPathComponent(".git/HEAD"), encoding: .utf8) else { return "Detached HEAD" }
        let t = head.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.hasPrefix("ref: refs/heads/") ? String(t.dropFirst("ref: refs/heads/".count)) : "Detached HEAD"
    }
}

struct EnvRepositoriesBlock: View {
    @Environment(\.colorScheme) private var scheme
    let threadId: String
    let primary: (name: String, branch: String)?
    @Binding var revision: Int
    @State private var showAll = false
    private static let cap = 3
    var body: some View {
        let _ = revision
        let extras = ThreadRepositories.list(threadId)
        VStack(spacing: 0) {
            EnvSectionHeader(title: "Repositories") {
                Button { addRepo() } label: { EnvGlyph(system: "plus", size: 11).frame(width: 22, height: 22).contentShape(Rectangle()) }
                    .buttonStyle(T3RowButtonStyle())
                    .help("Other repositories…")
                    .accessibilityLabel("Other repositories…")
            }
            if let p = primary {
                EnvCardRow(title: p.name, detail: p.branch) { T3Icon(name: .folderGit, size: 15, color: T3.fgMuted(scheme)) } trailing: { EmptyView() }
            }
            ForEach(showAll ? extras : Array(extras.prefix(Self.cap)), id: \.self) { path in
                EnvCardRow(title: (path as NSString).lastPathComponent, detail: ThreadRepositories.branch(path)) {
                    T3Icon(name: .folderGit, size: 15, color: T3.fgMuted(scheme))
                } trailing: { EmptyView() } action: { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
                .contextMenu {
                    Button("Remove from this thread") { ThreadRepositories.set(threadId, extras.filter { $0 != path }); revision += 1 }
                }
            }
            if extras.count > Self.cap {
                EnvCardRow(title: showAll ? "Show fewer" : "Show \(extras.count - Self.cap) more") {
                    EnvGlyph(system: showAll ? "chevron.up" : "chevron.down", size: 11)
                } trailing: { EmptyView() } action: { showAll.toggle() }
            }
        }
    }
    private func addRepo() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.prompt = "Add"
        if panel.runModal() == .OK, let u = panel.url {
            var l = ThreadRepositories.list(threadId)
            if !l.contains(u.path) { l.append(u.path) }
            ThreadRepositories.set(threadId, l); revision += 1
        }
    }
}

// MARK: Branch and pull request : ligne PR, lignes d'issues

struct EnvPullRequestRow: View {
    @Environment(\.colorScheme) private var scheme
    let pr: PullRequestSummary
    let onOpen: () -> Void
    let onFix: () -> Void
    /// Fusionne la tête lue à l'ouverture de la confirmation (garde de fusion).
    let onMerge: (String?) -> Void
    /// Lit la tête actuelle (headRefOid) quand la confirmation s'ouvre.
    let loadHead: () async -> String?
    let onReady: () -> Void
    let onStopWatching: () -> Void
    @State private var confirmMerge = false
    @State private var shownHead: String?
    var body: some View {
        HStack(spacing: 0) {
            EnvCardRow(title: "#\(pr.number)", detail: pr.title, axLabel: "Pull request #\(pr.number): \(pr.title)") {
                T3Icon(name: .gitPullRequest, size: 15, color: pr.isDraft ? T3.fgMuted(scheme) : Color.green)
            } trailing: { EmptyView() } action: { onOpen() }
            Menu {
                if pr.reviewDecision == "CHANGES_REQUESTED" { Button("Fix in this thread") { onFix() } }
                Button("Resolve") { if let u = URL(string: pr.url + "/conflicts") { NSWorkspace.shared.open(u) } }
                if pr.isDraft { Button("Ready") { onReady() } } else { Button("Merge") { Task { shownHead = await loadHead(); confirmMerge = true } } }
                Divider()
                Button("Stop watching #\(pr.number)") { onStopWatching() }
            } label: {
                EnvGlyph(system: "ellipsis", size: 12).frame(width: 28, height: 32).contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Pull request actions")
            .accessibilityLabel("Pull request actions")
        }
        .confirmationDialog("Merge #\(pr.number)?", isPresented: $confirmMerge) {
            Button("Merge") { onMerge(shownHead) }
            Button("Cancel", role: .cancel) {}
        }
    }
}

struct EnvIssueRows: View {
    @Environment(\.colorScheme) private var scheme
    let issues: [IssueSummary]
    let onOpen: (IssueSummary) -> Void
    var body: some View {
        ForEach(issues) { i in
            EnvCardRow(title: "#\(i.number)", detail: i.title, axLabel: "Issue #\(i.number): \(i.title)") {
                EnvGlyph(system: i.state.lowercased() == "open" ? "circle.circle" : "checkmark.circle", size: 13)
            } trailing: { EmptyView() } action: { onOpen(i) }
        }
    }
}

/// État de la carte (une seule ligne d'état dans FondationMacApp).
@MainActor
@Observable
final class EnvCardModel {
    var hovered: ThreadDetailsBlock?
    var editingScript: ProjectScript?
    var servers: [LocalServer] = []
    var reposRevision = 0
    var stoppedWatching: Set<UInt64> = []
    init() { ActivityRoute.install() }
}
