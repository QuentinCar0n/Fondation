import AppKit
import FondationKit
import SwiftUI

// Onboarding /welcome de T3 : agents (statut, Set up), "Add more agents", "Find my projects",
// case "usage stats", bouton Start. Toute installation demande une confirmation explicite.

enum OnboardingKeys {
    static let completed = "onboarding.completed"
    static let usageStats = "onboarding.usageStatsFromAgents"
}

struct WelcomeView: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.openURL) private var openURL
    @Bindable var store: FondationStoreViewModel
    /// Appelé après Start (onboarding marqué terminé dans UserDefaults).
    var onFinish: () -> Void = {}

    @AppStorage(OnboardingKeys.completed) private var completed = false
    @AppStorage(OnboardingKeys.usageStats) private var usageStats = true

    @State private var catalog: [AgentEntry] = []
    @State private var catalogError: String?
    @State private var installing: Set<String> = []
    @State private var installResults: [String: AgentInstallResult] = [:]
    @State private var installErrors: [String: String] = [:]
    @State private var showCommand: Set<String> = []
    @State private var pendingInstall: [AgentEntry] = []
    @State private var confirmInstall = false
    @State private var showMore = false
    @State private var showRegistry = false
    @State private var registry: [AcpRegistryEntry] = []
    @State private var enabling: Set<String> = []

    @State private var discovered: [DiscoveredProject]?
    @State private var discovering = false
    @State private var importSelected: Set<String> = []
    @State private var importAll = true
    @State private var reviewAll = false
    @State private var starting = false
    @State private var startError: String?
    /// Titre T3 au-dessus de `startError` : "Could not finish setup" ou "Some history was not imported".
    @State private var startErrorTitle: String?
    @State private var discoverError: String?
    @State private var otherFoldersOpen = false
    @State private var signingIn: Set<String> = []
    @State private var setupOpen: Set<String> = []
    @State private var installTerminal: String?
    @State private var installLines: [String] = []
    @State private var installRan = false
    @State private var cliState: CliCommandRow.CliState?
    @State private var cliAdded = false
    @State private var cliError: String?
    @State private var phoneOpen = false
    /// Simple interface: three numbered steps, the same on Mac and iOS (docs/ui-simplification/PLAN.md 2.5).
    /// Advanced keeps the full T3 /welcome page below.
    @UIModeSetting private var uiMode
    @State private var addingFolder = false

    private var core: [AgentEntry] { catalog.filter { $0.tier == "core" } }
    private var more: [AgentEntry] { catalog.filter { $0.tier != "core" } }

    private func isReady(_ a: AgentEntry) -> Bool {
        if !a.installed { return false }
        // Test de parité : FONDATION_SIGNIN_TEST=<id> montre cet agent installé mais pas connecté.
        if ProcessInfo.processInfo.environment["FONDATION_SIGNIN_TEST"] == a.id { return false }
        let statuses = store.providers.filter { $0.driverKind == a.id || $0.instanceId.hasPrefix(a.id) }
        return statuses.isEmpty || statuses.contains(where: \.available)
    }

    private var readyCount: Int { core.filter(isReady).count }
    private var installable: [AgentEntry] { core.filter { !$0.installed && $0.installCommand != nil && !installing.contains($0.id) } }
    private var importPaths: [String] {
        guard importAll, let d = discovered else { return [] }
        return d.filter { importSelected.contains($0.path) }.map(\.path)
    }

    /// Premier agent non prêt qui a une action : son bouton "Set up" est plein (bleu), les autres en contour.
    private var primaryAgentId: String? {
        core.first(where: { !isReady($0) && !$0.installed && ($0.installCommand != nil || $0.docsUrl != nil) })?.id
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if uiMode == .advanced {
                        header
                        OnbSeparator()
                        agentsSection
                        OnbSeparator()
                        projectsSection
                        OnbSeparator()
                        phoneSection
                        OnbSeparator()
                        WelcomeConnectSection() // W4ShellConnectOnboarding.swift
                        OnbSeparator()
                        terminalSection
                        OnbSeparator()
                    } else {
                        simpleHeader
                        OnbSeparator()
                        WelcomeConnectSection(label: "1  Sign in") // W4ShellConnectOnboarding.swift
                        OnbSeparator()
                        agentsSection
                        OnbSeparator()
                        projectsSection
                        OnbSeparator()
                    }
                    startRow.padding(.top, 26)
                }
                .frame(width: 720, alignment: .leading)
                .padding(.top, 80)
                .padding(.bottom, 96)
                .frame(maxWidth: .infinity)
            }
            .scrollIndicators(.never)
            footer
        }
        .overlay(alignment: .top) {
            // Capture de parité uniquement : FONDATION_ADDPROJECT=1 (ou newProject, gitURL…) affiche la palette
            // Add project centrée comme dans T3, sans passer par la feuille de la fenêtre principale.
            if let raw = ProcessInfo.processInfo.environment["FONDATION_ADDPROJECT"] {
                ZStack(alignment: .top) {
                    Color.black.opacity(0.78).ignoresSafeArea()
                    AddProjectSheet(store: store, initialSource: AddProjectSource(rawValue: raw))
                        .shadow(color: .black.opacity(0.9), radius: 36, y: 24)
                        .padding(.top, 278)
                }
            }
        }
        .background(OnbColor.canvas(scheme))
        .task {
            await loadCatalog()
            await store.refreshProviders()
            let env = ProcessInfo.processInfo.environment
            if env["FONDATION_WELCOME_MORE"] == "1" { showMore = true }
            if let id = env["FONDATION_INSTALL_ERROR_TEST"] { setupOpen.insert(id); installErrors[id] = "installer exited with status 1 (test)" }
            if env["FONDATION_WELCOME_PHONE"] == "1" { phoneOpen = true; await store.refreshAdminData() }
            if env["FONDATION_WELCOME_FIND"] != nil { await discover(); reviewAll = env["FONDATION_WELCOME_FIND"] == "review" }
        }
        .alert(confirmTitle, isPresented: $confirmInstall) {
            Button("Install") {
                let list = pendingInstall
                pendingInstall = []
                for a in list { Task { await install(a) } }
            }
            Button("Cancel", role: .cancel) { pendingInstall = [] }
        } message: {
            Text("This runs on your Mac:\n\n" + pendingInstall.compactMap(\.installCommandLine).joined(separator: "\n"))
        }
    }

    private var confirmTitle: String {
        pendingInstall.count == 1 ? "Install \(pendingInstall[0].label)?" : "Install \(pendingInstall.count) agents?"
    }

    // ── En-tête ──

    private var header: some View {
        HStack(alignment: .center, spacing: 0) {
            Group {
                if readyCount > 0 {
                    Text("You're set.").foregroundStyle(OnbColor.strong(scheme))
                        + Text(" \(readyCount) agent\(readyCount == 1 ? "" : "s") ready.").foregroundStyle(OnbColor.muted(scheme))
                } else {
                    Text("Set up an agent").foregroundStyle(OnbColor.strong(scheme))
                        + Text(" to get started.").foregroundStyle(OnbColor.muted(scheme))
                }
            }
            .font(.system(size: 24, weight: OnbColor.semibold))
            .tracking(-0.6)
            Spacer(minLength: 12)
            if !installable.isEmpty {
                OnbButton("Set up all", kind: .outline, size: .md) { pendingInstall = installable; confirmInstall = true }
            }
        }
        .frame(height: 32)
        .padding(.bottom, 40)
    }

    /// Simple interface: one title, three steps below.
    private var simpleHeader: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Welcome to Fondation").foregroundStyle(OnbColor.strong(scheme))
                .font(.system(size: 24, weight: OnbColor.semibold)).tracking(-0.6)
            Text("Three steps and you're ready to chat with your agents.")
                .font(.system(size: 14)).foregroundStyle(OnbColor.muted(scheme))
        }
        .padding(.bottom, 32)
    }

    /// Step 3 of the simple welcome: pick a folder (Clone and import stay in Add project).
    private var chooseFolderRow: some View {
        HStack(alignment: .center, spacing: 0) {
            Image(systemName: "folder.badge.plus").font(.system(size: 12.5))
                .foregroundStyle(OnbColor.muted(scheme))
                .frame(width: 16, height: 16).padding(.leading, 2)
                .frame(width: 32, alignment: .leading)
            VStack(alignment: .leading, spacing: 0) {
                Text("Add a project").font(.system(size: 14, weight: OnbColor.medium)).foregroundStyle(OnbColor.strong(scheme))
                    .frame(height: 20).offset(y: -1)
                Text("Choose a folder on this Mac. Your agents work inside it.")
                    .font(.system(size: 12)).foregroundStyle(OnbColor.muted(scheme))
            }
            Spacer(minLength: 11)
            OnbButton("Choose folder…", kind: .outline, size: .md, busy: addingFolder) { chooseFolder() }
                .disabled(addingFolder)
        }
        .padding(.bottom, 14)
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Add project"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        addingFolder = true
        Task {
            await store.createProject(name: url.lastPathComponent, rootPath: url.path)
            addingFolder = false
        }
    }

    private func sectionLabel(_ s: String) -> some View {
        Text(s).font(.system(size: 14)).foregroundStyle(OnbColor.muted(scheme))
            .frame(height: 40, alignment: .center).offset(y: -1)
            .padding(.top, 16)
            .frame(width: 136, alignment: .topLeading)
    }

    // ── Agents ──

    private var agentsSection: some View {
        HStack(alignment: .top, spacing: 0) {
            sectionLabel(uiMode == .advanced ? "Agents" : "2  AI provider")
            VStack(alignment: .leading, spacing: 0) {
                if let catalogError {
                    Text(catalogError).font(.system(size: 12)).foregroundStyle(T3.stop).padding(.bottom, 8)
                }
                if catalog.isEmpty && catalogError == nil {
                    ProgressView().controlSize(.small).frame(height: 136)
                }
                ForEach(Array(core.enumerated()), id: \.element.id) { idx, a in
                    agentRow(a).padding(.top, idx == 0 ? 0 : (idx == 1 ? 10 : 8))
                }
                if uiMode == .advanced {
                    moreAgentsRow.padding(.top, core.isEmpty ? 0 : 3)
                    if showMore { moreAgentsGrid }
                }
            }
            .padding(.top, 20)
            .padding(.bottom, showMore ? 23 : 16)
        }
    }

    @ViewBuilder private func agentRow(_ a: AgentEntry) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 0) {
                AgentLogo(id: a.id, label: a.label, size: 18)
                    .frame(width: 32, height: 40, alignment: .leading)
                    .padding(.leading, 1)
                    .padding(.trailing, -1)
                VStack(alignment: .leading, spacing: 0) {
                    Text(a.label).font(.system(size: 14, weight: OnbColor.medium)).foregroundStyle(OnbColor.strong(scheme))
                        .frame(height: 20).offset(y: -1)
                    statusLine(a).frame(height: 20).offset(y: -1)
                }
                Spacer(minLength: 8)
                agentAction(a).offset(y: 1)
            }
            .frame(height: 40)
            if setupOpen.contains(a.id) || installing.contains(a.id) || installResults[a.id] != nil || installErrors[a.id] != nil {
                setupSteps(a).padding(.leading, 32)
            }
            if signingIn.contains(a.id) {
                AgentSignInFlow(store: store, agent: a, onCancel: { signingIn.remove(a.id) }, onDone: {
                    signingIn.remove(a.id)
                    Task { await store.refreshProviders(); await loadCatalog() }
                })
                .padding(.leading, 32)
            }
        }
    }

    @ViewBuilder private func statusLine(_ a: AgentEntry) -> some View {
        if isReady(a) {
            HStack(spacing: 0) {
                HStack(spacing: 5) {
                    Image(systemName: "checkmark").font(.system(size: 10, weight: .semibold))
                        .frame(width: 14, height: 14)
                    Text("Ready").font(.system(size: 12, weight: OnbColor.medium))
                }
                .foregroundStyle(OnbColor.ready)
                if let v = store.providers.first(where: { $0.driverKind == a.id })?.version {
                    Text(" · \(v)").font(.system(size: 12)).foregroundStyle(OnbColor.muted(scheme))
                        .padding(.leading, 1)
                }
            }
        } else if a.installed {
            Text("Installed · not signed in").font(.system(size: 12)).foregroundStyle(OnbColor.muted(scheme))
        } else {
            Text("Not set up").font(.system(size: 12)).foregroundStyle(OnbColor.muted(scheme))
        }
    }

    @ViewBuilder private func agentAction(_ a: AgentEntry) -> some View {
        let kind: OnbButton.Kind = a.id == primaryAgentId ? .primary : .outline
        if installing.contains(a.id) {
            ProgressView().controlSize(.small)
        } else if a.installed {
            if !isReady(a) && !signingIn.contains(a.id) {
                OnbButton("Sign in", kind: kind == .primary ? .primary : .outline, size: .sm) { signingIn.insert(a.id) }
                    .accessibilityLabel("Sign in to \(a.label)")
            }
        } else if a.installCommand != nil {
            // T3 : "Set up" ouvre les étapes (Install, Open terminal, Show command) ; rien ne s'exécute sans "Install" confirmé.
            OnbButton("Set up", kind: kind, size: .sm) { setupOpen.insert(a.id) }
                .accessibilityLabel("Set up \(a.label)")
                .opacity(setupOpen.contains(a.id) ? 0 : 1)
        } else if let d = a.docsUrl, let u = URL(string: d) {
            OnbButton("Set up", kind: kind, size: .sm) { openURL(u) }
                .accessibilityLabel("Set up \(a.label)")
        }
    }

    private func setupSteps(_ a: AgentEntry) -> some View {
        let done = installResults[a.id]?.installed == true
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Step \(done ? 2 : 1) of 2").font(.system(size: 11, weight: OnbColor.medium)).foregroundStyle(OnbColor.muted(scheme))
                Spacer()
                if !installing.contains(a.id) {
                    OnbButton("Cancel", kind: .ghost, size: .sm) {
                        installResults[a.id] = nil; installErrors[a.id] = nil; showCommand.remove(a.id); setupOpen.remove(a.id)
                        if let t = installTerminal { installTerminal = nil; Task { await store.closeTerminal(terminalId: t) } }
                    }
                    .accessibilityLabel("Cancel setup: \(a.label)")
                }
            }
            HStack(spacing: 8) {
                stepIcon(done: done, running: installing.contains(a.id), failed: installErrors[a.id] != nil || installResults[a.id]?.ok == false)
                Text("Install \(a.label)").font(.system(size: 14)).foregroundStyle(OnbColor.strong(scheme))
                if installing.contains(a.id) { Text("Installing…").font(.system(size: 12)).foregroundStyle(OnbColor.muted(scheme)) }
                Spacer()
                if !done && !installing.contains(a.id) && installErrors[a.id] == nil && a.installCommand != nil {
                    OnbButton("Install", kind: .primary, size: .sm) { pendingInstall = [a]; confirmInstall = true }
                        .accessibilityLabel("Install \(a.label)")
                    OnbButton("Open terminal", kind: .outline, size: .sm) { Task { await openInstallTerminal(a) } }
                }
                OnbButton(showCommand.contains(a.id) ? "Hide command" : "Show command", kind: .ghost, size: .sm) {
                    if showCommand.contains(a.id) { showCommand.remove(a.id) } else { showCommand.insert(a.id) }
                }
            }
            if !done && !installing.contains(a.id) {
                Text(installTerminal != nil ? "Review the command, then press Enter to run it." : "Installs with the official installer.")
                    .font(.system(size: 12)).foregroundStyle(OnbColor.muted(scheme))
            }
            if let tid = installTerminal {
                HStack {
                    Text("This server cannot install it for you. Install it in a terminal here.").font(.system(size: 11)).foregroundStyle(OnbColor.muted(scheme))
                    Spacer()
                    OnbButton("Close", kind: .ghost, size: .sm) { installTerminal = nil; installRan = false; Task { await store.closeTerminal(terminalId: tid) } }
                }
                Text(installLines.joined(separator: "\n")).font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(OnbColor.strong(scheme)).frame(maxWidth: .infinity, minHeight: 60, alignment: .topLeading)
                    .padding(8).background(RoundedRectangle(cornerRadius: 8).fill(scheme == .dark ? Color.black.opacity(0.4) : T3.codeBg(scheme)))
                    .accessibilityLabel("Install terminal")
                    .focusable()
                    .onKeyPress(.return) {
                        // Entrée lance l'installation tapée : c'est l'action explicite de l'utilisateur, comme dans T3.
                        if !installRan { installRan = true; Task { await store.writeTerminal(terminalId: tid, input: "\r") } }
                        return .handled
                    }
            }
            if showCommand.contains(a.id), let cmd = a.installCommandLine {
                Text(cmd).font(.system(size: 11, design: .monospaced)).foregroundStyle(OnbColor.strong(scheme)).textSelection(.enabled)
                    .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                    .background(OnbColor.buttonBg(scheme))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(OnbColor.buttonBorder(scheme), lineWidth: 1))
            }
            if let err = installErrors[a.id] ?? (installResults[a.id]?.ok == false ? installResults[a.id]?.stderr : nil) {
                Text(err).font(.system(size: 11, design: .monospaced)).foregroundStyle(T3.stop).lineLimit(6).textSelection(.enabled)
                HStack(spacing: 8) {
                    Text("Could not install.").font(.system(size: 12)).foregroundStyle(OnbColor.muted(scheme))
                    OnbButton("Retry", kind: .outline, size: .sm) { pendingInstall = [a]; confirmInstall = true }
                }
            }
            HStack(spacing: 8) {
                stepIcon(done: false, running: false, failed: false).opacity(done ? 1 : 0.4)
                Text("Sign in to \(a.label)").font(.system(size: 14)).foregroundStyle(done ? OnbColor.strong(scheme) : OnbColor.muted(scheme))
                if done {
                    Text("run `\(a.binary)` in a terminal").font(.system(size: 12)).foregroundStyle(OnbColor.muted(scheme))
                    Spacer()
                    OnbButton("Sign in", kind: .outline, size: .sm) { signingIn.insert(a.id) }
                    OnbButton("Copy", kind: .ghost, size: .sm) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(a.binary, forType: .string)
                    }
                }
            }
        }
        .padding(.vertical, 8)
    }

    /// "Open terminal" de T3 : la commande d'installation est tapée dans un terminal du daemon, sans Entrée.
    private func openInstallTerminal(_ a: AgentEntry) async {
        guard let cmd = a.installCommandLine else { return }
        let tid = "install-\(a.id)-\(Int(Date().timeIntervalSince1970))"
        installTerminal = tid
        installErrors[a.id] = nil
        await store.openTerminal(terminalId: tid, cwd: NSHomeDirectory())
        guard store.terminalSnapshots[tid] != nil else {
            installTerminal = nil
            installErrors[a.id] = "Could not open the setup terminal."
            return
        }
        await store.writeTerminal(terminalId: tid, input: cmd)
        while installTerminal == tid {
            if let l = await AgentSignInFlow.fetchLines(store: store, tid) { installLines = l.filter { !$0.isEmpty } }
            try? await Task.sleep(for: .milliseconds(500))
        }
    }

    private func stepIcon(done: Bool, running: Bool, failed: Bool) -> some View {
        Group {
            if running { ProgressView().controlSize(.mini) }
            else if failed { Image(systemName: "xmark.circle.fill").foregroundStyle(T3.stop) }
            else if done { Image(systemName: "checkmark.circle.fill").foregroundStyle(OnbColor.ready) }
            else { Image(systemName: "circle").foregroundStyle(OnbColor.muted(scheme)) }
        }
        .font(.system(size: 12)).frame(width: 14, height: 14)
    }

    // ── Add more agents ──

    private var moreAgentsRow: some View {
        Button { withAnimation(.easeOut(duration: 0.15)) { showMore.toggle() } } label: {
            HStack(spacing: 0) {
                Image(systemName: "plus").font(.system(size: 12, weight: .regular))
                    .frame(width: 16, height: 16)
                    .padding(.leading, 2)
                    .frame(width: 32, alignment: .leading)
                Text("Add more agents").font(.system(size: 14)).foregroundStyle(OnbColor.muted(scheme))
                if !showMore {
                    HStack(spacing: 8) {
                        ForEach(more) { a in MiniAgentGlyph(id: a.id, label: a.label, size: 14) }
                        MiniAgentGlyph(id: "acp-registry", label: "ACP", size: 14)
                    }
                    .saturation(0)
                    .opacity(0.62)
                    .padding(.leading, 12)
                }
                Spacer(minLength: 8)
                Image(systemName: showMore ? "chevron.up" : "chevron.down").font(.system(size: 11, weight: OnbColor.medium))
                    .frame(width: 16, height: 16)
            }
            .foregroundStyle(OnbColor.muted(scheme))
            .offset(y: -1)
            .frame(height: 40)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.leading, 0)
        .accessibilityLabel("Add more agents")
    }

    private var moreAgentsGrid: some View {
        VStack(alignment: .leading, spacing: 12) {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 32), GridItem(.flexible(), spacing: 0)], alignment: .leading, spacing: 12) {
                ForEach(more) { a in moreTile(a) }
            }
            HStack(spacing: 0) {
                MiniAgentGlyph(id: "acp-registry", label: "ACP", size: 16)
                    .foregroundStyle(OnbColor.muted(scheme))
                    .padding(.leading, 2)
                    .frame(width: 32, alignment: .leading)
                Text("More agents in the ACP Registry").font(.system(size: 14)).foregroundStyle(OnbColor.muted(scheme))
                Spacer()
                OnbButton("Browse", kind: .outline, size: .sm) {
                    showRegistry = true
                    Task { registry = (try? await store.fetchAcpRegistryEntries()) ?? [] }
                }
                .popover(isPresented: $showRegistry, arrowEdge: .bottom) { registryPopover }
            }
            .frame(height: 24)
        }
        .padding(.top, 7)
    }

    private func moreTile(_ a: AgentEntry) -> some View {
        let on = store.providers.contains { $0.instanceId == a.acpInstanceId }
        return HStack(spacing: 0) {
            MiniAgentGlyph(id: a.id, label: a.label, size: 16)
                .padding(.leading, 2)
                .frame(width: 32, alignment: .leading)
            Text(a.label).font(.system(size: 14)).foregroundStyle(OnbColor.strong(scheme)).lineLimit(1)
            Spacer(minLength: 8)
            if enabling.contains(a.id) || installing.contains(a.id) {
                ProgressView().controlSize(.mini)
            } else if on {
                Text("On").font(.system(size: 12, weight: OnbColor.medium)).foregroundStyle(OnbColor.ready)
            } else if a.acpInstanceId != nil && a.installed {
                OnbButton("Turn on", kind: .outline, size: .sm) { Task { await enable(a) } }
            } else if !a.installed, a.installCommand != nil {
                OnbButton("Turn on", kind: .outline, size: .sm) { pendingInstall = [a]; confirmInstall = true }
            } else if !a.installed, let d = a.docsUrl, let u = URL(string: d) {
                OnbButton("Turn on", kind: .outline, size: .sm) { openURL(u) }
            } else {
                // Ni commande d'installation ni doc : bouton visible comme dans T3, sans effet hors aide.
                OnbButton("Turn on", kind: .outline, size: .sm) {}
                    .help("\(a.label) is not installed on this Mac")
            }
        }
        .frame(height: 24)
        .help(installErrors[a.id] ?? a.installCommandLine ?? a.docsUrl ?? "")
    }

    private var registryPopover: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("ACP Registry").font(.system(size: 14, weight: OnbColor.medium)).padding(12)
            Divider()
            if registry.isEmpty {
                ProgressView().padding(20).frame(maxWidth: .infinity)
            }
            ForEach(registry) { r in
                HStack {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(r.label).font(.system(size: 14))
                        Text(r.binaryPath ?? r.instanceId).font(.system(size: 11, design: .monospaced)).foregroundStyle(OnbColor.muted(scheme))
                    }
                    Spacer()
                    if store.providers.contains(where: { $0.instanceId == r.instanceId }) {
                        Text("On").font(.system(size: 12)).foregroundStyle(OnbColor.ready)
                    } else if let a = catalog.first(where: { $0.acpInstanceId == r.instanceId }), a.installed {
                        OnbButton("Turn on", kind: .outline, size: .sm) { Task { await enable(a) } }
                    } else {
                        Text("Not installed").font(.system(size: 12)).foregroundStyle(OnbColor.muted(scheme))
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
            }
        }
        .frame(width: 320)
    }

    // ── Projets ──

    private var projectsSection: some View {
        HStack(alignment: .top, spacing: 0) {
            sectionLabel(uiMode == .advanced ? "Projects" : "3  Add a project")
            VStack(alignment: .leading, spacing: 0) {
                if uiMode != .advanced { chooseFolderRow }
                if let discoverError {
                    HStack(spacing: 8) {
                        Text("Could not check projects. \(discoverError)").font(.system(size: 12)).foregroundStyle(T3.stop)
                            .lineLimit(2)
                        Spacer()
                        OnbButton("Retry", kind: .outline, size: .sm) { Task { await discover() } }
                            .accessibilityLabel("Retry")
                    }
                    .padding(.bottom, 8)
                }
                if let d = discovered {
                    discoveredBlock(d)
                } else {
                    bringInRow
                    if uiMode == .advanced {
                    HStack(alignment: .center, spacing: 14) {
                        OnbCheckbox(isOn: $usageStats)
                        Text("Also show my usage stats from these agents, read locally from their logs on this Mac")
                            .font(.system(size: 12)).foregroundStyle(OnbColor.muted(scheme))
                            .lineLimit(1)
                            .onTapGesture { usageStats.toggle() }
                    }
                    .frame(height: 16)
                    .padding(.leading, 34)
                    .padding(.top, 10)
                    }
                }
            }
            .padding(.top, 20)
            .padding(.bottom, 21)
        }
    }

    private var bringInRow: some View {
        HStack(alignment: .center, spacing: 0) {
            Image(systemName: "folder.badge.questionmark").font(.system(size: 12.5))
                .foregroundStyle(OnbColor.muted(scheme))
                .frame(width: 16, height: 16)
                .padding(.leading, 2)
                .frame(width: 32, alignment: .leading)
            VStack(alignment: .leading, spacing: 0) {
                Text("Bring in your projects").font(.system(size: 14, weight: OnbColor.medium)).foregroundStyle(OnbColor.strong(scheme))
                    .frame(height: 20).offset(y: -1)
                Text("Fondation can read your Claude Code and Codex session history to find the folders you worked in, and their git status.")
                    .font(.system(size: 12)).foregroundStyle(OnbColor.muted(scheme))
                    .lineSpacing(1)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Spacer(minLength: 11)
            OnbButton("Find my projects", kind: .outline, size: .md, busy: discovering) { Task { await discover() } }
                .disabled(discovering)
        }
    }

    @ViewBuilder private func discoveredBlock(_ d: [DiscoveredProject]) -> some View {
        let fresh = d.filter { !$0.alreadyAdded }
        if fresh.isEmpty {
            HStack(spacing: 0) {
                Image(systemName: "folder.badge.questionmark").font(.system(size: 12.5))
                    .foregroundStyle(OnbColor.muted(scheme))
                    .frame(width: 16, height: 16).padding(.leading, 2).frame(width: 32, alignment: .leading)
                VStack(alignment: .leading, spacing: 0) {
                    Text(d.isEmpty ? "No projects found" : "You're all caught up").font(.system(size: 14, weight: OnbColor.medium))
                        .foregroundStyle(OnbColor.strong(scheme)).frame(height: 20).offset(y: -1)
                    Text(d.isEmpty ? "Nothing in your Claude Code and Codex history yet" : "Your recent projects are already added")
                        .font(.system(size: 12)).foregroundStyle(OnbColor.muted(scheme)).frame(height: 16)
                }
                Spacer()
            }
        } else {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 0) {
                    OnbCheckbox(isOn: $importAll)
                        .padding(.leading, 2)
                        .frame(width: 32, alignment: .leading)
                    VStack(alignment: .leading, spacing: 0) {
                        Text("Import \(importSelected.count) project\(importSelected.count == 1 ? "" : "s") and their threads")
                            .font(.system(size: 14, weight: OnbColor.medium)).foregroundStyle(OnbColor.strong(scheme)).frame(height: 20).offset(y: -1)
                        Text("From your Claude Code and Codex history")
                            .font(.system(size: 12)).foregroundStyle(OnbColor.muted(scheme)).frame(height: 16)
                    }
                    Spacer(minLength: 8)
                    Button { reviewAll.toggle() } label: {
                        HStack(spacing: 6) {
                            Text(reviewAll ? "Hide" : "Review all \(fresh.count)")
                            Image(systemName: reviewAll ? "chevron.up" : "chevron.down").font(.system(size: 10, weight: OnbColor.medium))
                                .frame(width: 14, height: 14)
                        }
                        .font(.system(size: 12, weight: OnbColor.medium)).foregroundStyle(OnbColor.muted(scheme))
                        .padding(.horizontal, 8).frame(height: 24)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                if reviewAll {
                    HStack(spacing: 4) {
                        Text("\(importSelected.count) of \(fresh.count) selected").font(.system(size: 12)).foregroundStyle(OnbColor.muted(scheme))
                        Spacer()
                        OnbButton("Select all", kind: .ghostStrong, size: .sm) { importSelected = Set(fresh.map(\.path)) }
                        OnbButton("Select none", kind: .ghostStrong, size: .sm) { importSelected = [] }
                    }
                    .padding(.leading, 2)
                    .frame(height: 24)
                    .padding(.top, 8)
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(fresh.filter(\.isGit)) { p in discoveredRow(p) }
                            otherFolders(fresh.filter { !$0.isGit })
                        }
                    }
                    .frame(maxHeight: 340)
                    .padding(.top, 3)
                }
            }
        }
    }

    private func discoveredRow(_ p: DiscoveredProject) -> some View {
        let on = Binding(
            get: { importSelected.contains(p.path) },
            set: { if $0 { importSelected.insert(p.path) } else { importSelected.remove(p.path) } }
        )
        let lower = p.sources.map { $0.lowercased() }
        return HStack(spacing: 0) {
            OnbCheckbox(isOn: on).padding(.leading, 2).frame(width: 28, alignment: .leading)
            Text(p.name).font(.system(size: 14, weight: .medium)).foregroundStyle(OnbColor.strong(scheme))
                .lineLimit(1).truncationMode(.tail)
                .frame(maxWidth: 180, alignment: .leading)
                .layoutPriority(1)
            Text(p.path).font(.system(size: 11, design: .monospaced)).foregroundStyle(OnbColor.muted(scheme))
                .lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 8)
            HStack(spacing: 8) {
                AgentLogo(id: "claude", label: "Claude", size: 12).opacity(lower.contains(where: { $0.contains("claude") }) ? 1 : 0)
                AgentLogo(id: "codex", label: "Codex", size: 12).opacity(lower.contains(where: { $0.contains("codex") }) ? 1 : 0)
            }
            .padding(.leading, 12)
            Text("\(p.sessionCount)").font(.system(size: 12)).foregroundStyle(OnbColor.muted(scheme))
                .frame(width: 40, alignment: .trailing).padding(.leading, 26)
            Text(T3.relative(p.lastUsedMs)).font(.system(size: 12)).foregroundStyle(OnbColor.muted(scheme))
                .frame(width: 36, alignment: .trailing).padding(.leading, 4)
            Spacer().frame(width: 14)
        }
        .frame(height: 34)
        .contentShape(Rectangle())
        .onTapGesture { on.wrappedValue.toggle() }
    }

    private var startRow: some View {
        HStack {
            if let startError {
                VStack(alignment: .leading, spacing: 2) {
                    if let startErrorTitle { Text(startErrorTitle).font(.system(size: 12, weight: .medium)).foregroundStyle(T3.stop) }
                    Text(startError).font(.system(size: 12)).foregroundStyle(startErrorTitle == nil ? T3.stop : OnbColor.muted(scheme))
                        .lineLimit(3).textSelection(.enabled)
                }
            } else if starting {
                Text("One moment.").font(.system(size: 12)).foregroundStyle(OnbColor.muted(scheme))
            }
            Spacer()
            OnbButton(startLabel,
                      kind: .primary, size: .lg, busy: starting) { Task { await start() } }
                .keyboardShortcut(.defaultAction)
                .disabled(starting)
        }
    }

    private var startLabel: String {
        if importPaths.isEmpty { return readyCount == 0 ? "Start without an agent" : "Start" }
        return importPaths.count == 1 ? "Import 1 project and start" : "Import \(importPaths.count) projects and start"
    }

    // ── Bas de page ──

    @State private var showPrivacy = false

    /// T3 : les dossiers hors dépôt git sont groupés sous "Other folders" (case tri-état, "n folders", repliable).
    @ViewBuilder private func otherFolders(_ others: [DiscoveredProject]) -> some View {
        if !others.isEmpty {
            let picked = others.filter { importSelected.contains($0.path) }.count
            HStack(spacing: 0) {
                Button {
                    if picked == others.count { others.forEach { importSelected.remove($0.path) } }
                    else { others.forEach { importSelected.insert($0.path) } }
                } label: {
                    Image(systemName: picked == others.count ? "checkmark.square.fill" : picked > 0 ? "minus.square.fill" : "square")
                        .font(.system(size: 14)).foregroundStyle(picked > 0 ? OnbColor.accent(scheme) : OnbColor.muted(scheme))
                }
                .buttonStyle(.plain).padding(.leading, 2).frame(width: 28, alignment: .leading)
                .accessibilityLabel("Select other folders")
                Button { otherFoldersOpen.toggle() } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.right").font(.system(size: 10)).rotationEffect(.degrees(otherFoldersOpen ? 90 : 0))
                        Text("Other folders").font(.system(size: 14))
                        Spacer()
                        Text("\(others.count) folder\(others.count == 1 ? "" : "s")").font(.system(size: 12))
                    }
                    .foregroundStyle(OnbColor.muted(scheme)).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Other folders")
                Spacer().frame(width: 14)
            }
            .frame(height: 34)
            if otherFoldersOpen {
                ForEach(others) { p in discoveredRow(p).padding(.leading, 20) }
            }
        }
    }

    // ── Téléphone (T3 : "Use T3 Code on your phone", QR "Scan with your phone to get the app.") ──

    /// T3 : "Use t3 from any terminal. Adds one line to ~/.zshrc." + Add to PATH, ici pour `fondationd`.
    /// Agit sur la machine (lien ~/.local/bin et ~/.zshrc) : jamais pressé par les robots.
    private var terminalSection: some View {
        HStack(alignment: .top, spacing: 0) {
            sectionLabel("Terminal")
            HStack(spacing: 0) {
                Image(systemName: "terminal").font(.system(size: 13)).foregroundStyle(OnbColor.muted(scheme))
                    .frame(width: 32, alignment: .leading)
                VStack(alignment: .leading, spacing: 2) {
                    Text(cliAdded ? "Added to ~/.zshrc. Open a new terminal to use fondationd." : "Use fondationd from any terminal. Adds one line to ~/.zshrc.")
                        .font(.system(size: 14)).foregroundStyle(OnbColor.strong(scheme))
                    if let cliError { Text(cliError).font(.system(size: 12)).foregroundStyle(OnbColor.muted(scheme)) }
                }
                Spacer()
                if let s = cliState, !(s.installed && s.onPath), !cliAdded {
                    OnbButton(s.installed ? "Add to PATH" : "Install", kind: .outline, size: .sm) {
                        do {
                            if s.installed { try CliCommandRow.addToPath() } else { try CliCommandRow.install() }
                            cliAdded = true; cliError = nil
                        } catch { cliError = "Something went wrong." }
                        Task { cliState = await CliCommandRow.probe() }
                    }
                    .disabled(s.source == nil && !s.installed)
                    .accessibilityLabel(s.installed ? "Add to PATH" : "Install fondationd command")
                }
            }
            .frame(minHeight: 40)
            .padding(.vertical, 16)
        }
        .task { cliState = await CliCommandRow.probe() }
    }

    private var phoneSection: some View {
        HStack(alignment: .top, spacing: 0) {
            sectionLabel("Phone")
            VStack(alignment: .leading, spacing: 12) {
                Button {
                    phoneOpen.toggle()
                    if phoneOpen && store.pairingInfo == nil { Task { await store.refreshAdminData() } }
                } label: {
                    HStack(spacing: 0) {
                        Image(systemName: "iphone").font(.system(size: 13)).foregroundStyle(OnbColor.muted(scheme))
                            .frame(width: 32, alignment: .leading)
                        Text("Use Fondation on your phone").font(.system(size: 14, weight: OnbColor.medium)).foregroundStyle(OnbColor.strong(scheme))
                        Spacer()
                        Image(systemName: "chevron.down").font(.system(size: 10)).rotationEffect(.degrees(phoneOpen ? 180 : 0))
                            .foregroundStyle(OnbColor.muted(scheme))
                    }
                    .frame(height: 40).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Use Fondation on your phone")
                if phoneOpen {
                    HStack(alignment: .top, spacing: 20) {
                        VStack(alignment: .leading, spacing: 16) {
                            HStack(alignment: .top, spacing: 8) {
                                Text("1").font(.system(size: 12, weight: .medium)).foregroundStyle(OnbColor.muted(scheme)).frame(width: 16)
                                Text("Scan with your phone to get the app.").font(.system(size: 14)).foregroundStyle(OnbColor.strong(scheme))
                            }
                            HStack(alignment: .top, spacing: 8) {
                                Text("2").font(.system(size: 12, weight: .medium)).foregroundStyle(OnbColor.muted(scheme)).frame(width: 16)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("Open the app and scan the code again to reach this Mac.").font(.system(size: 14)).foregroundStyle(OnbColor.strong(scheme))
                                    if let p = store.pairingInfo {
                                        Text("Fingerprint \(p.fingerprint)").font(.system(size: 11, design: .monospaced)).foregroundStyle(OnbColor.muted(scheme))
                                        OnbButton("Copy link", kind: .ghost, size: .sm) {
                                            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(p.uri, forType: .string)
                                        }
                                    }
                                }
                            }
                        }
                        Spacer()
                        VStack(spacing: 6) {
                            if let p = store.pairingInfo {
                                QRCodeView(payload: p.uri).frame(width: 128, height: 128)
                                    .padding(6).background(RoundedRectangle(cornerRadius: 8).fill(Color.white))
                                    .accessibilityLabel("qr-code")
                            } else {
                                ProgressView().controlSize(.small).frame(width: 140, height: 140)
                            }
                            Text("Fondation app for iPhone and iPad").font(.system(size: 11)).foregroundStyle(OnbColor.muted(scheme))
                        }
                    }
                    .padding(.leading, 32).padding(.bottom, 8)
                }
            }
            .padding(.top, 20).padding(.bottom, 16)
        }
    }

    private var footer: some View {
        (Text("Fondation sends no product usage data anywhere. Everything stays on this Mac, see the ")
            + Text("privacy policy").underline()
            + Text("."))
            .font(.system(size: 11))
            .foregroundStyle(OnbColor.footer(scheme))
            .frame(width: 720, alignment: .leading)
            .padding(.bottom, 34)
            .frame(maxWidth: .infinity)
            .onTapGesture { showPrivacy = true }
            // T3 : lien "privacy policy" ; exposé comme un lien pour l'accessibilité.
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("privacy policy")
            .accessibilityAddTraits(.isLink)
            .accessibilityAction { showPrivacy = true }
            .popover(isPresented: $showPrivacy, arrowEdge: .top) {
                Text("Fondation runs entirely on this Mac. It reads agent history and logs locally to find projects and usage, and never uploads analytics.")
                    .font(.system(size: 12)).frame(width: 300).padding(12)
            }
    }

    // ── Actions ──

    private func loadCatalog() async {
        do {
            catalog = try await store.fetchAgentCatalog()
            catalogError = nil
        } catch {
            catalogError = error.localizedDescription
        }
    }

    private func install(_ a: AgentEntry) async {
        installing.insert(a.id)
        installErrors[a.id] = nil
        defer { installing.remove(a.id) }
        do {
            // L'utilisateur vient de confirmer dans l'alerte : seul chemin qui envoie confirmed == true.
            installResults[a.id] = try await store.installAgent(id: a.id, confirmed: true)
        } catch {
            installErrors[a.id] = error.localizedDescription
        }
        await loadCatalog()
    }

    private func enable(_ a: AgentEntry) async {
        enabling.insert(a.id)
        defer { enabling.remove(a.id) }
        do { try await store.enableAgent(id: a.id) } catch { installErrors[a.id] = error.localizedDescription }
    }

    private func discover() async {
        discovering = true
        defer { discovering = false }
        do {
            if ProcessInfo.processInfo.environment["FONDATION_WELCOME_FIND_FAIL"] == "1" && discoverError == nil {
                throw NSError(domain: "fondation", code: 1, userInfo: [NSLocalizedDescriptionKey: "The server did not answer."])
            }
            let d = try await store.discoverProjects(limit: 60)
            discoverError = nil
            discovered = d
            let fresh = d.filter { !$0.alreadyAdded }
            // Comme T3 : seuls les projets actifs (plusieurs sessions, utilisés ce mois-ci) sont cochés d'office.
            let monthAgo = Int64(Date().addingTimeInterval(-30 * 86400).timeIntervalSince1970 * 1000)
            let picked = fresh.filter { $0.sessionCount >= 3 && $0.lastUsedMs >= monthAgo }
            importSelected = Set((picked.isEmpty ? Array(fresh.prefix(3)) : picked).map(\.path))
        } catch {
            discoverError = error.localizedDescription
        }
    }

    private func start() async {
        starting = true
        defer { starting = false }
        startError = nil; startErrorTitle = nil
        if !importPaths.isEmpty {
            do {
                let r = try await store.importProjects(paths: importPaths)
                if !r.skipped.isEmpty {
                    // Les projets importés restent : l'onboarding s'arrête pour montrer ce qui manque.
                    startErrorTitle = "Some history was not imported"
                    startError = r.skipped.map { "\(($0.path as NSString).lastPathComponent): \($0.reason)" }.joined(separator: ", ")
                    importAll = false
                    return
                }
            } catch {
                startErrorTitle = "Could not finish setup"
                startError = error.localizedDescription
                return
            }
        }
        completed = true
        onFinish()
    }
}

// ── Primitives visuelles de l'onboarding (valeurs mesurées sur T3 /welcome, thème sombre) ──

enum OnbColor {
    /// Bleu des boutons pleins et des cases cochées (oklch(0.571 0.21 264)).
    /// Accent des boutons primaires : bleu T3 d'origine, sinon l'accent du thème (Claude corail, Codex monochrome ou vert).
    static func accent(_ s: ColorScheme) -> Color {
        T3.theme == .t3 ? T3.hex(0x356AF4) : T3.accent(s)
    }
    /// Texte et coche posés sur l'accent (sombre sur l'accent blanc de Codex en sombre).
    static func onAccent(_ s: ColorScheme) -> Color {
        T3.theme == .t3 ? .white : T3.onAccent(s)
    }
    /// Vert "Ready" (emerald-400).
    static let ready = T3.hex(0x00D492)
    /// Poids natifs équivalents au rendu web (CoreText épaissit le texte clair sur fond sombre).
    static let medium: Font.Weight = .regular
    static let semibold: Font.Weight = .medium
    static func canvas(_ s: ColorScheme) -> Color { T3.canvas(s) }
    static func strong(_ s: ColorScheme) -> Color { s == .dark ? T3.hex(0xF5F5F5) : T3.textStrong(s) }
    static func muted(_ s: ColorScheme) -> Color { s == .dark ? T3.hex(0xA1A1A1) : T3.textMuted(s) }
    static func footer(_ s: ColorScheme) -> Color { s == .dark ? T3.hex(0xA1A1A1, 0.7) : T3.textDim(s) }
    static func separator(_ s: ColorScheme) -> Color { s == .dark ? T3.hex(0xFFFFFF, 0.048) : T3.divider(s) }
    static func buttonBg(_ s: ColorScheme) -> Color { s == .dark ? T3.hex(0xFFFFFF, 0.035) : T3.hex(0x000000, 0.02) }
    static func buttonBorder(_ s: ColorScheme) -> Color { s == .dark ? T3.hex(0xFFFFFF, 0.11) : T3.composerBorder(s) }
}

struct OnbSeparator: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View { Rectangle().fill(OnbColor.separator(scheme)).frame(height: 1) }
}

/// Bouton T3 : plein (bleu), contour, ou fantôme. Tailles sm 24 px / 12 pt, md 28 px / 14 pt, lg 32 px / 14 pt.
struct OnbButton: View {
    enum Kind { case primary, outline, ghost, ghostStrong }
    enum Size { case sm, md, lg }
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var enabled
    let title: String
    var kind: Kind = .outline
    var size: Size = .md
    var busy = false
    let action: () -> Void

    init(_ title: String, kind: Kind = .outline, size: Size = .md, busy: Bool = false, action: @escaping () -> Void) {
        self.title = title; self.kind = kind; self.size = size; self.busy = busy; self.action = action
    }

    private var height: CGFloat { size == .sm ? 24 : (size == .md ? 28 : 32) }
    private var hpad: CGFloat { size == .sm ? 9 : (size == .md ? 10 : 12) }
    private var fontSize: CGFloat { size == .sm ? 12 : 14 }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if busy { ProgressView().controlSize(.mini) }
                Text(title).font(.system(size: fontSize, weight: OnbColor.medium)).lineLimit(1)
            }
            .foregroundStyle(fg)
            .padding(.horizontal, hpad)
            .frame(height: height)
            .background(bg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(border, lineWidth: 1))
            .contentShape(Rectangle())
            .opacity(enabled ? 1 : 0.64)
        }
        .buttonStyle(.plain)
    }

    private var fg: Color {
        switch kind {
        case .primary: OnbColor.onAccent(scheme)
        case .outline, .ghostStrong: OnbColor.strong(scheme)
        case .ghost: OnbColor.muted(scheme)
        }
    }
    private var bg: Color {
        switch kind {
        case .primary: OnbColor.accent(scheme)
        case .outline: OnbColor.buttonBg(scheme)
        case .ghost, .ghostStrong: .clear
        }
    }
    private var border: Color {
        switch kind {
        case .primary: OnbColor.accent(scheme)
        case .outline: OnbColor.buttonBorder(scheme)
        case .ghost, .ghostStrong: .clear
        }
    }
}

/// Case à cocher T3 : 16 px, coins 4, bleue cochée avec coche blanche.
struct OnbCheckbox: View {
    @Environment(\.colorScheme) private var scheme
    @Binding var isOn: Bool
    var body: some View {
        Button { isOn.toggle() } label: {
            ZStack {
                if isOn {
                    RoundedRectangle(cornerRadius: 4, style: .continuous).fill(OnbColor.accent(scheme))
                    CheckGlyph().stroke(OnbColor.onAccent(scheme), style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                        .frame(width: 9, height: 7)
                } else {
                    RoundedRectangle(cornerRadius: 4, style: .continuous).fill(OnbColor.buttonBg(scheme))
                    RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(OnbColor.buttonBorder(scheme), lineWidth: 1)
                }
            }
            .frame(width: 16, height: 16)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct CheckGlyph: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.minY + r.height * 0.55))
        p.addLine(to: CGPoint(x: r.minX + r.width * 0.36, y: r.maxY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.minY))
        return p
    }
}

// ── Logos d'agents dessinés (pas de fichiers téléchargés) ──

/// Logo de marque d'un agent : étoile Claude, fleur Codex, arche Antigravity, marques officielles
/// OpenCode, Gemini, Kiro et Pi (FondationKit `ProviderBrandMark`) ; pastille d'initiales sinon.
/// `id` : marque du démon (`ProviderInstanceStatus.logoKey`), driver, id d'instance ou binaire ;
/// le nom sert d'indice de secours (« OpenCode (ACP) »).
struct AgentLogo: View {
    @Environment(\.colorScheme) private var scheme
    let id: String
    let label: String
    var size: CGFloat = 18

    var body: some View {
        Group {
            switch ProviderBrand.resolve(id, label) {
            case .claude?:
                T3Icon(name: .claude, size: size)
            case .codex?:
                T3Icon(name: .openai, size: size, color: T3.fg(scheme))
            case .antigravity?:
                // Marque Antigravity de T3 (image du bundle T3).
                Image("AntigravityMark").resizable().interpolation(.high).scaledToFit()
            case let b? where b.hasVectorMark:
                ProviderBrandMark(brand: b, size: size, tint: T3.fg(scheme))
            default:
                ProviderInitialsMark(label: label, size: size)
            }
        }
        .frame(width: size, height: size)
    }
}

/// Étoile à rayons irréguliers façon Claude.
struct ClaudeBurst: Shape {
    func path(in r: CGRect) -> Path {
        let c = CGPoint(x: r.midX, y: r.midY)
        let R = min(r.width, r.height) / 2
        let lens: [CGFloat] = [1.0, 0.82, 0.96, 0.78, 1.0, 0.86, 0.94, 0.8, 1.0, 0.84, 0.92, 0.79]
        var p = Path()
        for (i, l) in lens.enumerated() {
            let a = CGFloat(i) / CGFloat(lens.count) * 2 * .pi - .pi / 2 + 0.12
            p.move(to: CGPoint(x: c.x + cos(a) * R * 0.18, y: c.y + sin(a) * R * 0.18))
            p.addLine(to: CGPoint(x: c.x + cos(a) * R * l, y: c.y + sin(a) * R * l))
        }
        return p
    }
}

/// Logo façon OpenAI / Codex : anneau, hexagone central et six rayons en tourbillon.
struct CodexBlossom: Shape {
    func path(in r: CGRect) -> Path {
        let s = min(r.width, r.height)
        let c = CGPoint(x: r.midX, y: r.midY)
        let ro = s * 0.46, ri = s * 0.2
        var p = Path()
        p.addEllipse(in: CGRect(x: c.x - ro, y: c.y - ro, width: ro * 2, height: ro * 2))
        var hex: [CGPoint] = []
        for i in 0..<6 {
            let a = (CGFloat(i) * 60 + 30) * .pi / 180
            hex.append(CGPoint(x: c.x + cos(a) * ri, y: c.y + sin(a) * ri))
        }
        p.addLines(hex + [hex[0]])
        for (i, v) in hex.enumerated() {
            let a = (CGFloat(i) * 60 + 30 + 100) * .pi / 180
            let u = CGVector(dx: cos(a), dy: sin(a))
            let px = v.x - c.x, py = v.y - c.y
            let b = px * u.dx + py * u.dy
            let t = -b + sqrt(max(0, b * b - (px * px + py * py - ro * ro)))
            p.move(to: v)
            p.addLine(to: CGPoint(x: v.x + u.dx * t, y: v.y + u.dy * t))
        }
        return p
    }
}

/// Arche en cloche façon Antigravity.
struct AntigravityArch: Shape {
    func path(in r: CGRect) -> Path {
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: r.minX + x * r.width, y: r.minY + y * r.height) }
        var p = Path()
        p.move(to: pt(0.0, 0.88))
        p.addCurve(to: pt(0.5, 0.0), control1: pt(0.2, 0.78), control2: pt(0.28, 0.0))
        p.addCurve(to: pt(1.0, 0.88), control1: pt(0.72, 0.0), control2: pt(0.8, 0.78))
        p.addQuadCurve(to: pt(0.74, 0.98), control: pt(0.9, 1.06))
        p.addCurve(to: pt(0.5, 0.42), control1: pt(0.64, 0.8), control2: pt(0.58, 0.42))
        p.addCurve(to: pt(0.26, 0.98), control1: pt(0.42, 0.42), control2: pt(0.36, 0.8))
        p.addQuadCurve(to: pt(0.0, 0.88), control: pt(0.1, 1.06))
        p.closeSubpath()
        return p
    }
}

/// Petites icônes des agents "Add more agents" (couleur ; la ligne repliée les passe en gris).
struct MiniAgentGlyph: View {
    let id: String
    let label: String
    var size: CGFloat = 14

    var body: some View {
        Group {
            switch id.lowercased() {
            case "fx":
                Text("ƒx").font(.system(size: size * 0.95, design: .serif)).italic().foregroundStyle(.white)
                    .fixedSize()
            case let k where k.hasPrefix("grok"):
                Image(systemName: "cube.fill").font(.system(size: size * 0.82)).foregroundStyle(.white)
            case "kiro":
                ZStack {
                    RoundedRectangle(cornerRadius: size * 0.24, style: .continuous).fill(T3.hex(0x7B5BFF))
                    UnevenRoundedRectangle(topLeadingRadius: size * 0.2, bottomLeadingRadius: size * 0.04,
                                           bottomTrailingRadius: size * 0.04, topTrailingRadius: size * 0.2)
                        .fill(.white).frame(width: size * 0.4, height: size * 0.5)
                }
            case let k where k.hasPrefix("muse") || k.hasPrefix("meta"):
                Image(systemName: "infinity").font(.system(size: size * 0.78, weight: .semibold)).foregroundStyle(T3.hex(0x1D74F5))
            case "opencode":
                ProviderBrandMark(brand: .opencode, size: size, tint: .white)
            case "pi":
                ProviderBrandMark(brand: .pi, size: size)
            case let k where k.hasPrefix("gemini"):
                ProviderBrandMark(brand: .gemini, size: size)
            case "acp-registry":
                AcpLoops().stroke(style: StrokeStyle(lineWidth: max(1, size * 0.09))).padding(.vertical, size * 0.3)
            default:
                Text(T3.monogram(label)).font(.system(size: size * 0.5, weight: .bold, design: .monospaced)).foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size)
    }
}

private struct AcpLoops: Shape {
    func path(in r: CGRect) -> Path {
        let w = r.width / 3
        var p = Path()
        for i in 0..<3 { p.addEllipse(in: CGRect(x: r.minX + CGFloat(i) * w, y: r.minY, width: w, height: r.height)) }
        return p
    }
}

// MARK: - Connexion d'un agent (T3 : onboarding-agent-setup, étape "Sign in to <agent>")
// Lance la commande de connexion de l'agent dans un terminal du daemon, lit sa sortie et en tire
// l'adresse de connexion ("Open <host>" puis "<host> opened · Open again"), le code d'appareil
// ("Your code", "Copy your code") ; "Paste the code" + "Finish" renvoie le code collé au terminal.
// "Start again" relance ; "Other ways to sign in › Use a terminal" tape la commande sans l'exécuter
// ("Review the command, then press Enter to run it.", Close).

struct AgentSignInFlow: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.openURL) private var openURL
    let store: FondationStoreViewModel
    let agent: AgentEntry
    var onCancel: () -> Void
    var onDone: () -> Void

    enum Phase: Equatable { case preparing, page, failed, done }
    @State private var phase: Phase = .preparing
    @State private var terminalId = ""
    @State private var url: URL?
    @State private var opened = false
    @State private var deviceCode: String?
    @State private var pasted = ""
    @State private var finishing = false
    @State private var showOther = false
    @State private var reviewTerminal: String?
    @State private var reviewRan = false
    @State private var reviewLines: [String] = []
    @State private var codeCopied = false
    @State private var generation = 0
    @FocusState private var terminalFocused: Bool

    private func runReviewed(_ rid: String) {
        guard !reviewRan else { return }
        reviewRan = true
        Task { await store.writeTerminal(terminalId: rid, input: "\r") }
    }

    static func command(for a: AgentEntry) -> String {
        if let c = ProcessInfo.processInfo.environment["FONDATION_SIGNIN_CMD"], !c.isEmpty { return c }
        switch a.id {
        case "claude": return "claude auth login"
        case "codex": return "codex login --device-auth"
        default: return "\(a.binary) login"
        }
    }

    private var host: String { url?.host ?? "the sign-in page" }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Sign in to \(agent.label)").font(.system(size: 14)).foregroundStyle(OnbColor.strong(scheme))
                Spacer()
                OnbButton("Cancel", kind: .ghost, size: .sm) { Task { await stop(); onCancel() } }
                    .accessibilityLabel("Cancel setup: \(agent.label)")
            }
            switch phase {
            case .preparing:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Getting the sign-in page ready…").font(.system(size: 12)).foregroundStyle(OnbColor.muted(scheme))
                }
            case .page:
                if let url {
                    HStack(spacing: 6) {
                        if opened {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(OnbColor.ready).font(.system(size: 12))
                            Text("\(host) opened").font(.system(size: 12)).foregroundStyle(OnbColor.strong(scheme))
                            Text("·").foregroundStyle(OnbColor.muted(scheme))
                            OnbButton("Open again", kind: .ghost, size: .sm) { openURL(url) }
                        } else {
                            Text("Sign in at \(host)").font(.system(size: 12)).foregroundStyle(OnbColor.strong(scheme))
                            OnbButton("Open \(host)", kind: .primary, size: .sm) { openURL(url); opened = true }
                                .help(deviceCode != nil ? "This opens \(host) in a new tab. Paste your code there." : "")
                        }
                        Spacer()
                        OnbButton("Copy link", kind: .ghost, size: .sm) {
                            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(url.absoluteString, forType: .string)
                        }
                    }
                }
                if let deviceCode {
                    HStack(spacing: 8) {
                        Text("Your code").font(.system(size: 12)).foregroundStyle(OnbColor.muted(scheme))
                        Text(deviceCode).font(.system(size: 14, weight: .semibold, design: .monospaced)).foregroundStyle(OnbColor.strong(scheme))
                            .textSelection(.enabled)
                        OnbButton(codeCopied ? "Copied" : "Copy your code", kind: .ghost, size: .sm) {
                            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(deviceCode, forType: .string)
                            codeCopied = true
                        }
                        .accessibilityLabel("Copy your code")
                    }
                    Text("Enter it at \(host).").font(.system(size: 12)).foregroundStyle(OnbColor.muted(scheme))
                    // Le flux suit la sortie de la commande de connexion et passe à "Signed in." seul.
                    Text("Finish signing in at \(host). This page updates when you are done.")
                        .font(.system(size: 12)).foregroundStyle(OnbColor.muted(scheme))
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(host) shows a code when you finish. Paste it here.")
                            .font(.system(size: 12)).foregroundStyle(OnbColor.strong(scheme))
                        Text("Paste the code").font(.system(size: 12)).foregroundStyle(OnbColor.muted(scheme))
                        HStack(spacing: 8) {
                            // T3 : champ mot de passe pour Claude, champ texte (adresse) pour les autres agents.
                            Group {
                                if agent.id == "claude" { SecureField("", text: $pasted) } else { TextField("", text: $pasted) }
                            }
                            .textFieldStyle(.roundedBorder).frame(maxWidth: 320)
                            .accessibilityLabel("Paste the code")
                            .onSubmit { finish() }
                            OnbButton("Finish", kind: .outline, size: .sm, busy: finishing) { finish() }
                                .disabled(pasted.trimmingCharacters(in: .whitespaces).isEmpty || finishing)
                        }
                    }
                }
                if finishing {
                    Text("Checking your sign-in…").font(.system(size: 12)).foregroundStyle(OnbColor.muted(scheme))
                }
            case .failed:
                HStack(spacing: 8) {
                    Text("Could not sign in. Try again.").font(.system(size: 12)).foregroundStyle(T3.stop)
                    OnbButton("Retry sign-in", kind: .outline, size: .sm) { Task { await begin() } }
                }
            case .done:
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(OnbColor.ready).font(.system(size: 12))
                    Text("Signed in.").font(.system(size: 12)).foregroundStyle(OnbColor.strong(scheme))
                }
            }
            if phase == .page || phase == .preparing {
                OnbButton("Start again", kind: .ghost, size: .sm) { Task { await begin() } }
            }
            otherWays
        }
        .padding(.vertical, 8)
        .task { await begin() }
        .onDisappear { let t = terminalId; let r = reviewTerminal; Task { await store.closeTerminal(terminalId: t); if let r { await store.closeTerminal(terminalId: r) } } }
    }

    @ViewBuilder private var otherWays: some View {
        Button { showOther.toggle() } label: {
            HStack(spacing: 4) {
                Image(systemName: "chevron.right").font(.system(size: 9)).rotationEffect(.degrees(showOther ? 90 : 0))
                Text("Other ways to sign in").font(.system(size: 12))
            }
            .foregroundStyle(OnbColor.muted(scheme)).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Other ways to sign in")
        if showOther {
            if let rid = reviewTerminal {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(reviewRan ? "Sign in from a terminal here. This page updates when you are done." : "Review the command, then press Enter to run it.")
                            .font(.system(size: 11, weight: .medium)).foregroundStyle(OnbColor.muted(scheme))
                        Spacer()
                        OnbButton("Close", kind: .ghost, size: .sm) {
                            Task { await store.closeTerminal(terminalId: rid); reviewTerminal = nil; reviewRan = false }
                        }
                    }
                    ScrollView {
                        Text(reviewLines.joined(separator: "\n")).font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(OnbColor.strong(scheme)).frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(height: 120).padding(8)
                    .background(RoundedRectangle(cornerRadius: 8).fill(scheme == .dark ? Color.black.opacity(0.4) : T3.codeBg(scheme)))
                    .accessibilityLabel("Sign-in terminal")
                    // Comme le terminal de T3 : Entrée dans le terminal lance la commande relue.
                    .focusable()
                    .focused($terminalFocused)
                    .onKeyPress(.return) { runReviewed(rid); return .handled }
                    .onAppear { terminalFocused = true }
                    if !reviewRan {
                        Button("Run") { runReviewed(rid) }
                            .accessibilityLabel("Enter runs command")
                    }
                }
            } else {
                OnbButton("Use a terminal", kind: .outline, size: .sm) { Task { await openReviewTerminal() } }
            }
        }
    }

    private func snapshotLines(_ tid: String) async -> [String]? { await Self.fetchLines(store: store, tid) }

    static func fetchLines(store: FondationStoreViewModel, _ tid: String) async -> [String]? {
        let u = store.baseURL.appendingPathComponent("api/terminals/\(tid)/snapshot")
        guard let (d, r) = try? await URLSession.shared.data(from: u), (r as? HTTPURLResponse)?.statusCode == 200,
              let snap = try? JSONDecoder().decode(TerminalSnapshot.self, from: d) else { return nil }
        // Les lignes pleines continuent sur la suivante (adresse longue coupée par le terminal).
        var out: [String] = []
        var carry = ""
        for l in snap.lines {
            let full = l.count >= Int(snap.cols)
            carry += full ? l : l.trimmingCharacters(in: .whitespaces)
            if !full { out.append(carry); carry = "" }
        }
        if !carry.isEmpty { out.append(carry) }
        return out
    }

    static func parse(_ lines: [String]) -> (url: URL?, code: String?, ok: Bool, failed: Bool) {
        let text = lines.joined(separator: "\n")
        var url: URL?
        if let r = text.range(of: #"https://[^\s"'<>]+"#, options: .regularExpression) { url = URL(string: String(text[r])) }
        var code: String?
        if let r = text.range(of: #"\b[A-Z0-9]{4}-[A-Z0-9]{4,5}\b"#, options: .regularExpression) { code = String(text[r]) }
        let lower = text.lowercased()
        let ok = lower.contains("login successful") || lower.contains("logged in") || lower.contains("successfully signed in") || lower.contains("signed in as")
        let failed = lower.contains("invalid code") || lower.contains("login failed") || lower.contains("authentication failed") || lower.contains("oauth error")
        return (url, code, ok, failed)
    }

    private func begin() async {
        await stop()
        generation += 1
        let gen = generation
        phase = .preparing; url = nil; opened = false; deviceCode = nil; pasted = ""; finishing = false
        let tid = "signin-\(agent.id)-\(Int(Date().timeIntervalSince1970))"
        terminalId = tid
        await store.openTerminal(terminalId: tid, cwd: NSHomeDirectory())
        await store.writeTerminal(terminalId: tid, input: Self.command(for: agent) + "\r")
        while gen == generation && phase != .done {
            try? await Task.sleep(for: .milliseconds(500))
            guard gen == generation, let lines = await snapshotLines(tid) else { continue }
            let p = Self.parse(lines)
            if p.ok {
                phase = .done; finishing = false
                await store.closeTerminal(terminalId: tid)
                try? await Task.sleep(for: .seconds(2))
                onDone(); return
            }
            if p.failed { phase = .failed; finishing = false; return }
            if let u = p.url, url == nil {
                url = u; phase = .page
                // Test de parité : FONDATION_SIGNIN_CODE pré-remplit "Paste the code" (la saisie AX n'atteint pas le champ).
                if let c = ProcessInfo.processInfo.environment["FONDATION_SIGNIN_CODE"], !c.isEmpty { pasted = c }
            }
            if let c = p.code, deviceCode == nil, url != nil { deviceCode = c }
        }
    }

    private func finish() {
        let code = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else { return }
        finishing = true
        pasted = ""
        Task { await store.writeTerminal(terminalId: terminalId, input: code + "\r") }
    }

    private func stop() async {
        if !terminalId.isEmpty { await store.closeTerminal(terminalId: terminalId) }
    }

    private func openReviewTerminal() async {
        let rid = "signin-review-\(agent.id)-\(Int(Date().timeIntervalSince1970))"
        reviewTerminal = rid; reviewRan = false
        await store.openTerminal(terminalId: rid, cwd: NSHomeDirectory())
        await store.writeTerminal(terminalId: rid, input: Self.command(for: agent))
        while reviewTerminal == rid {
            if let l = await snapshotLines(rid) { reviewLines = l.filter { !$0.isEmpty } }
            if reviewRan, let l = await snapshotLines(rid), Self.parse(l).ok { onDone(); return }
            try? await Task.sleep(for: .milliseconds(500))
        }
    }
}
