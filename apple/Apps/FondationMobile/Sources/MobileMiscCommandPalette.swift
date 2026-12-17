import SwiftUI
import UIKit
import FondationKit

// [ios-misc] Palette de commandes, copie de features/keyboard/CommandPalette.tsx (T3 iOS).
// Ouverte par ⌘K (clavier matériel, comme HardwareKeyboardCommandProvider) ou FONDATION_PALETTE=1.
// Fond assombri "Close command palette", carte verre 600 x 520 max (rayon 20), champ loupe
// "Search commands, projects, and threads…", lignes 44 pt (icône 20, titre, détail, ⌘1 à ⌘9),
// actions puis projets ("New thread · <env>") puis threads ("Untitled thread", "<projet> · <env>"),
// résultats de messages sous "In messages" (Searching… / Couldn't search messages / No results).

extension Notification.Name {
    /// Commande de thread lancée depuis la palette (files, agents, terminal, review, copyThreadReference).
    static let mobilePaletteCommand = Notification.Name("fondation.mobile.paletteCommand")
}

enum MobilePaletteAction: Equatable {
    case compose
    case newThread(projectId: String)
    case addProject
    case tab(String)
    case settings(String)
    case openThread(String)
    case threadCommand(String)
    case triage // [ios-screens] MobileScreensTriage.swift
}

struct MobileCommandPalette: View {
    @Bindable var store: FondationStoreViewModel
    let activeThreadId: String?
    let onAction: (MobilePaletteAction) -> Void
    let onClose: () -> Void

    @State private var query = ""
    @State private var selection = 0
    @State private var messageHits: [SearchHit] = []
    @State private var searching = false
    @State private var searchFailed = false
    @FocusState private var focused: Bool
    @AppStorage("fondation.mobile.boringSidebar") private var boringSidebar = true
    static let boringSidebarId = "toggleBoringSidebar"
    @UIModeSetting private var uiMode // [ui-mode]
    /// [ui-mode] Commands shown only in advanced mode (PLAN.md 2.5: the palette stays, advanced commands hide).
    static let advancedIds: Set<String> = [
        "threadRows", "environments", "scheduledTasks", "workflows", boringSidebarId, "triage",
        "agents", "copyThreadReference", "shareWithGuest", "continueElsewhere",
    ]

    struct Item: Identifiable, Equatable {
        enum Kind { case action, project, thread }
        let id: String
        let kind: Kind
        let title: String
        var detail: String? = nil
        var icon: String = "command"
        var monogram: String? = nil
        var terms: [String] = []
        var fromMessages = false
        var snippet: String? = nil
        /// Auteur du passage trouvé (« You: » / « Agent: »).
        var snippetSource: String? = nil
        let action: MobilePaletteAction
    }

    private var envLabel: String { msHostLabel(store) }
    private var projects: [Project] { store.userProjects } // [bots] no "New thread in <bot project>"
    private var threads: [ThreadSummary] { (store.shell?.activeThreads ?? []).filter { $0.isSideChat != true } }
    private var activeThread: ThreadSummary? { threads.first { $0.id == activeThreadId } }

    private var items: [Item] {
        var actions: [Item] = [
            Item(id: "newTask", kind: .action, title: uiMode == .advanced ? "New thread in…" : "New chat in…", icon: "square.and.pencil", terms: ["new task", "chat", "create", "project"], action: .compose),
            Item(id: "addProject", kind: .action, title: "Add project", icon: "folder.badge.plus", terms: ["folder", "clone", "repository", "git"], action: .addProject),
            Item(id: "settings", kind: .action, title: "Open settings", icon: "gearshape", terms: ["preferences", "configuration"], action: .tab("settings")),
            Item(id: "appearance", kind: .action, title: "Appearance", icon: "paintbrush.pointed", terms: ["theme", "colors", "dark", "light"], action: .settings("Appearance")),
            Item(id: "threadRows", kind: .action, title: "Thread rows", icon: "text.alignleft", terms: ["customize", "layout", "sidebar", "card", "branch", "worktree", "environment", "row height"], action: .settings("Thread rows")),
            Item(id: "environments", kind: .action, title: "Manage environments", icon: "desktopcomputer", terms: ["connections", "server", "remote"], action: .settings("Environments")),
            Item(id: "scheduledTasks", kind: .action, title: "Scheduled tasks", icon: "clock", terms: ["schedule", "automations", "recurring"], action: .settings("Scheduled tasks")),
            Item(id: "usage", kind: .action, title: "Usage", icon: "chart.bar.xaxis", terms: ["limits", "accounts", "quota"], action: .tab("usage")),
            Item(id: "archive", kind: .action, title: uiMode == .advanced ? "Archived threads" : "Archived chats", icon: "archivebox", terms: ["restore", "history"], action: .settings("Archive")),
            Item(id: "workflows", kind: .action, title: "Workflows", icon: "point.3.connected.trianglepath.dotted", terms: ["runs", "questions", "needs you"], action: .settings("Workflows")),
        ]
        // [w4] T3 toggleBoringSidebar : bascule le réglage Labs « Boring sidebar (group by project) ».
        actions.append(Item(id: Self.boringSidebarId, kind: .action,
                            title: boringSidebar ? "Stop grouping chats by project" : "Group chats by project", icon: "folder",
                            terms: ["toggle boring sidebar", "boring sidebar", "group by project", "project folders", "Boring sidebar (group by project)"],
                            action: .settings("Labs")))
        // T3 : "Triage an issue" seulement si l'environnement annonce capabilities.triage ; le sous-titre nomme la machine.
        if MobileScreensTriage.supported(store) {
            actions.append(Item(id: "triage", kind: .action, title: "Triage an issue", detail: "On \(envLabel)", icon: "stethoscope",
                                terms: ["triage", "bug", "issue", "report", "broken", "debug", "help", "support"], action: .triage))
        }
        if let t = activeThread, let p = projects.first(where: { $0.id == t.projectId }) {
            actions.insert(Item(id: "newThread", kind: .action, title: "New thread in \(p.name)", icon: "square.and.pencil", terms: ["new task", "chat", "create"], action: .newThread(projectId: p.id)), at: 0)
        }
        if activeThread != nil {
            let threadActions: [(String, String, String, [String])] = [
                ("files", "Go to file", "doc.text.magnifyingglass", ["open", "files", "browse", "search"]),
                ("agents", "Agents", "person.2", ["subagents", "agents", "workers"]),
                ("terminal", "Open terminal", "terminal", ["shell", "console"]),
                ("review", "Review changes", "plusminus", ["diff", "git", "pull request"]),
                ("copyThreadReference", "Copy PR link or thread", "link", ["reference", "clipboard"]),
            ]
            actions += threadActions.map { Item(id: $0.0, kind: .action, title: $0.1, icon: $0.2, terms: $0.3, action: .threadCommand($0.0)) }
            // [ios-screens] T3 CommandPalette.tsx 455-492 : lien invité, puis passation si le fil ne tourne pas.
            actions.append(Item(id: "shareWithGuest", kind: .action, title: "Share with guest", icon: "person.badge.plus",
                                terms: ["share", "guest", "invite", "link", "teammate"], action: .threadCommand("shareWithGuest")))
            if let t = activeThread, t.linkOrigin != "subagent", !MobileScreensGuestShare.isRunning(t) {
                actions.append(Item(id: "continueElsewhere", kind: .action, title: "Continue on another machine", icon: "arrow.right.circle",
                                    terms: ["continue", "move", "hand off", "handoff", "machine", "environment"], action: .threadCommand("continueElsewhere")))
            }
        }
        let projectItems = projects.map { p in
            Item(id: "project:\(p.id)", kind: .project, title: p.name, detail: "New thread · \(envLabel)", monogram: p.monogram,
                 terms: [p.rootPath, "new thread", "project"], action: .newThread(projectId: p.id))
        }
        let threadItems = threads.sorted { $0.updatedAtMs > $1.updatedAtMs }.map { t in
            let pname = projects.first { $0.id == t.projectId }?.name
            return Item(id: "thread:\(t.id)", kind: .thread, title: t.title.isEmpty ? "Untitled thread" : t.title,
                        detail: [pname, envLabel].compactMap { $0 }.joined(separator: " · "), icon: "text.bubble",
                        action: .openThread(t.id))
        }
        let all = actions + projectItems + threadItems
        return uiMode == .advanced ? all : all.filter { !Self.advancedIds.contains($0.id) }
    }

    private var results: [Item] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        if q.isEmpty { return items.filter { $0.id != "thread:\(activeThreadId ?? "")" } }
        let commandsOnly = q.hasPrefix(">")
        let needle = commandsOnly ? String(q.dropFirst()).trimmingCharacters(in: .whitespaces) : q
        let matched = items.filter { item in
            if commandsOnly && item.kind != .action { return false }
            if needle.isEmpty { return true }
            return item.title.lowercased().contains(needle) || item.terms.contains { $0.lowercased().contains(needle) }
                || (item.detail?.lowercased().contains(needle) ?? false)
        }
        if commandsOnly { return matched }
        let shown = Set(matched.map(\.id))
        var seen = Set<String>()
        let messageItems: [Item] = messageHits.compactMap { hit in
            let key = "thread:\(hit.threadId)"
            guard !shown.contains(key), seen.insert(key).inserted,
                  let t = (store.shell?.activeThreads ?? []).first(where: { $0.id == hit.threadId }) else { return nil }
            let pname = projects.first { $0.id == t.projectId }?.name
            return Item(id: key, kind: .thread, title: t.title.isEmpty ? "Untitled thread" : t.title,
                        detail: [pname, envLabel].compactMap { $0 }.joined(separator: " · "), icon: "text.bubble",
                        fromMessages: true, snippet: hit.snippet, snippetSource: hit.source, action: .openThread(t.id))
        }
        return matched + messageItems.prefix(8)
    }

    var body: some View {
        let results = self.results
        let sel = min(selection, max(results.count - 1, 0))
        ZStack {
            Color.black.opacity(0.45).ignoresSafeArea()
                .onTapGesture { onClose() }
                .accessibilityElement()
                .accessibilityLabel("Close command palette")
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { onClose() }
            GeometryReader { geo in
                VStack(spacing: 0) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass").font(.system(size: 15)).foregroundStyle(T3M.muted)
                        TextField("Search commands, projects, and threads…", text: $query)
                            .font(.system(size: 16)).foregroundStyle(T3M.fg)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .submitLabel(.go)
                            .focused($focused)
                            .accessibilityLabel("Search commands, projects, and threads")
                            .onSubmit { if results.indices.contains(sel) { run(results[sel]) } }
                            .onChange(of: query) { _, _ in selection = 0 }
                    }
                    .frame(minHeight: 38)
                    .padding(.leading, 11).padding(.trailing, 10)
                    .padding(.horizontal, 12).padding(.top, 14).padding(.bottom, 10)

                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 0) {
                                if results.isEmpty {
                                    Text(searching ? "Searching…" : searchFailed ? "Couldn't search messages" : "No results")
                                        .font(.system(size: 16)).foregroundStyle(T3M.muted)
                                        .frame(maxWidth: .infinity).padding(20)
                                }
                                ForEach(Array(results.enumerated()), id: \.element.id) { i, item in
                                    if item.fromMessages && !(i > 0 && results[i - 1].fromMessages) {
                                        Text("In messages").font(.system(size: 12)).foregroundStyle(T3M.muted)
                                            .frame(minHeight: 26, alignment: .bottomLeading).padding(.horizontal, 20).padding(.top, 8)
                                    }
                                    row(item, index: i, selected: i == sel).id(item.id)
                                }
                                if !results.isEmpty && searching && !query.hasPrefix(">") {
                                    Text("Searching messages…").font(.system(size: 12)).foregroundStyle(T3M.muted)
                                        .padding(.horizontal, 20).padding(.top, 8)
                                }
                            }
                            .padding(.bottom, 8)
                        }
                        .scrollDismissesKeyboard(.never)
                        .onChange(of: selection) { _, s in
                            if results.indices.contains(s) { proxy.scrollTo(results[s].id, anchor: .center) }
                        }
                    }
                }
                .frame(width: min(600, geo.size.width - 32), height: min(520, geo.size.height - 80))
                .background(T3.hex(0x161616).opacity(0.92), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .mobilePaletteGlass()
                .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(T3M.border, lineWidth: 1))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityAddTraits(.isModal)
            }
            .padding(.vertical, 16)
        }
        .background(paletteKeys(results: results, sel: sel))
        .onAppear {
            focused = true
            if let q = UserDefaults.standard.string(forKey: "FONDATION_PALETTE_QUERY") { query = q }
        }
        .task(id: query) { await searchMessages() }
    }

    private func row(_ item: Item, index: Int, selected: Bool) -> some View {
        Button { run(item) } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 0) {
                        Group {
                            if let m = item.monogram {
                                Text(m).font(.system(size: 10, weight: .bold)).foregroundStyle(T3M.fg)
                                    .frame(width: 20, height: 20).background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                            } else {
                                Image(systemName: item.icon).font(.system(size: 17)).foregroundStyle(selected ? T3M.fg : T3M.muted)
                            }
                        }
                        .frame(width: 40, alignment: .center).padding(.trailing, 0)
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(item.title).font(.system(size: 16)).foregroundStyle(T3M.fg).lineLimit(1)
                            if item.kind != .action, let d = item.detail {
                                Text(d).font(.system(size: 14)).foregroundStyle(T3M.muted).lineLimit(1)
                            }
                        }
                    }
                    if let s = item.snippet {
                        SearchMatchExcerpt(snippet: s, source: item.snippetSource, query: query, size: 13).padding(.leading, 40)
                    } else if item.kind == .action, let d = item.detail {
                        Text(d).font(.system(size: 13)).foregroundStyle(T3M.muted).lineLimit(1).padding(.leading, 40)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if index < 9 {
                    Text("⌘\(index + 1)").font(.system(size: 14)).monospacedDigit().foregroundStyle(T3M.muted)
                        .frame(minWidth: 32, alignment: .trailing)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 4)
            .frame(minHeight: 44)
            .background(selected ? Color.white.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .padding(.horizontal, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    /// Flèches haut/bas, Échap, ⌘K et ⌘1 à ⌘9 (PALETTE_COMMANDS de T3).
    private func paletteKeys(results: [Item], sel: Int) -> some View {
        ZStack {
            Button("") { selection = results.isEmpty ? 0 : (sel + 1) % results.count }.keyboardShortcut(.downArrow, modifiers: [])
            Button("") { selection = results.isEmpty ? 0 : (sel - 1 + results.count) % results.count }.keyboardShortcut(.upArrow, modifiers: [])
            Button("") { onClose() }.keyboardShortcut(.escape, modifiers: [])
            Button("") { onClose() }.keyboardShortcut("k", modifiers: .command)
            ForEach(1...9, id: \.self) { n in
                Button("") { if results.indices.contains(n - 1) { run(results[n - 1]) } }
                    .keyboardShortcut(KeyEquivalent(Character("\(n)")), modifiers: .command)
            }
        }
        .opacity(0).accessibilityHidden(true)
    }

    private func run(_ item: Item) {
        if item.id == Self.boringSidebarId {
            boringSidebar.toggle()
            onClose()
            return
        }
        onClose()
        let action = item.action
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { onAction(action) }
    }

    private func searchMessages() async {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard q.count >= 2, !q.hasPrefix(">") else { messageHits = []; searching = false; searchFailed = false; return }
        searching = true
        try? await Task.sleep(for: .milliseconds(200))
        guard !Task.isCancelled else { return }
        var comps = URLComponents(url: store.baseURL.appendingPathComponent("api/search"), resolvingAgainstBaseURL: false)
        comps?.queryItems = [URLQueryItem(name: "q", value: q)]
        do {
            guard let url = comps?.url else { return }
            let (data, _) = try await URLSession.shared.data(from: url)
            guard !Task.isCancelled else { return }
            messageHits = try JSONDecoder().decode([SearchHit].self, from: data)
            searchFailed = false
        } catch {
            if !Task.isCancelled { searchFailed = true; messageHits = [] }
        }
        if !Task.isCancelled { searching = false }
    }
}

extension View {
    @ViewBuilder
    func mobilePaletteGlass() -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular.tint(T3.hex(0x161616).opacity(0.2)), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        } else {
            self
        }
    }
}

/// Copie du presse-papiers pour "Copy PR link or thread" (T3 copie le lien de PR, sinon la référence du thread).
@MainActor
enum MobileThreadReference {
    static func copy(store: FondationStoreViewModel, threadId: String) {
        let t = store.shell?.activeThreads.first { $0.id == threadId }
        UIPasteboard.general.string = "\(t?.title ?? "Untitled thread") (\(threadId))"
    }
}

enum MobilePaletteSheet: Identifiable, Equatable {
    case settings(String), addProject, agents(String)
    case handoff(String), guestShare(String) // [ios-screens]
    var id: String {
        switch self {
        case .settings(let t): return "settings:\(t)"
        case .addProject: return "addProject"
        case .agents(let t): return "agents:\(t)"
        case .handoff(let t): return "handoff:\(t)"
        case .guestShare(let t): return "guestShare:\(t)"
        }
    }
}

/// Monte la palette sur la racine : ⌘K (clavier matériel), FONDATION_PALETTE=1, et les feuilles
/// qu'elle ouvre (pages de réglages en formSheet comme openSettings de T3, Add project, Agents).
struct MobilePaletteHost: ViewModifier {
    @Bindable var store: FondationStoreViewModel
    @Binding var show: Bool
    @Binding var sheet: MobilePaletteSheet?
    let activeThreadId: String?
    let onAction: (MobilePaletteAction) -> Void

    func body(content: Content) -> some View {
        content
            .background {
                Button("") { show.toggle() }.keyboardShortcut("k", modifiers: .command)
                    .opacity(0).accessibilityHidden(true)
            }
            .overlay {
                if show {
                    MobileCommandPalette(store: store, activeThreadId: activeThreadId, onAction: onAction) {
                        withAnimation(.easeOut(duration: 0.15)) { show = false }
                    }
                    .transition(.opacity)
                }
            }
            .sheet(item: $sheet) { s in
                switch s {
                case .settings(let title):
                    NavigationStack {
                        Group {
                            if title == "Environments" { MobileEnvironmentsScreen(store: store) }
                            else if title == "Workflows" { MobileWorkflowsScreen(store: store) }
                            else { MobileSettingsDetail(store: store, title: title) }
                        }
                        .toolbar { ToolbarItem(placement: .topBarLeading) { Button("Done") { sheet = nil } } }
                    }
                case .addProject:
                    MobileAddProjectSheet(store: store)
                case .agents(let tid):
                    MobileBackgroundWorkSheet(store: store, threadId: tid) { id in
                        sheet = nil
                        NotificationCenter.default.post(name: .mobileReplaceThread, object: id)
                    }
                    .presentationDetents([.medium, .large])
                case .handoff(let tid): // [ios-screens] T3 ThreadHandoffSheet depuis la palette
                    if let t = (store.shell?.activeThreads ?? []).first(where: { $0.id == tid }) {
                        MobileThreadHandoffSheet(store: store, thread: t)
                    }
                case .guestShare(let tid): // [ios-screens] T3 ThreadGuestShareSheet
                    MobileScreensGuestShareSheet(store: store, threadId: tid)
                        .presentationDetents([.medium, .large])
                }
            }
            // [ios-misc] Watch live / Transcript / Ask the agent first d'un run : ferme la feuille puis ouvre le fil.
            .onReceive(NotificationCenter.default.publisher(for: .mobileWorkflowOpenThread)) { n in
                guard let id = n.object as? String else { return }
                sheet = nil
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(400))
                    NotificationCenter.default.post(name: .mobileOpenThreadFromIssue, object: id)
                }
            }
            .task {
                if MobileListsDebug.flag("FONDATION_WORKFLOWS_OPEN") {
                    try? await Task.sleep(for: .seconds(1.5))
                    sheet = .settings("Workflows")
                }
                if MobileListsDebug.flag("FONDATION_PALETTE") {
                    try? await Task.sleep(for: .seconds(1.5))
                    show = true
                }
            }
    }
}
