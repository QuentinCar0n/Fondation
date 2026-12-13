import AppKit
import FondationKit
import SwiftUI

// ── Source control & issues ──

struct SourceHost: Identifiable {
    let id: String
    let name: String
    let probe: String?       // commande de détection
    let hint: String         // aide d'installation
    let issues: Bool         // traqueur d'issues seulement
}

struct SourceControlSettingsPage: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    @Binding var scopeProject: String
    @AppStorage(Pref.autoPull) private var autoPull = true
    @AppStorage(Pref.removeAgentCredits) private var removeCredits = false
    @AppStorage(Pref.mergeMethod) private var mergeMethod = "last"
    @AppStorage(Pref.gitEnabled) private var gitEnabled = true
    @AppStorage(Pref.commitWriting) private var commitWriting = "repo_conventions"
    @AppStorage(Pref.reviewGuides) private var reviewGuides = true
    @AppStorage(Pref.hideAccounts) private var hideAccounts = false
    @AppStorage(Pref.commitInstructions) private var commitInstructions = ""
    @AppStorage(Pref.followPRTemplates) private var followTemplates = true
    @AppStorage(Pref.writerModelOn) private var writerModelOn = false
    @AppStorage(Pref.writerModel) private var writerModel = ""
    @AppStorage(Pref.reviewModelOn) private var reviewModelOn = false
    @AppStorage(Pref.reviewModel) private var reviewModel = ""
    @AppStorage(Pref.reviewInstructions) private var reviewInstructions = ""
    @State private var gitVersion = "Checking…"
    @State private var probes: [String: String] = [:]
    @State private var expanded: Set<String> = Set((ProcessInfo.processInfo.environment["FONDATION_SETTINGS_EXPAND"] ?? "").split(separator: ",").map(String.init))

    static let hosts: [SourceHost] = [
        .init(id: "github", name: "GitHub", probe: "gh --version | head -1 && gh auth status 2>&1 | grep -m1 -i 'logged in'", hint: "Install the GitHub CLI (`brew install gh`), then run `gh auth login`.", issues: false),
        .init(id: "origin", name: "Cursor Origin", probe: "origin --version", hint: "Install the Origin CLI with `curl -fsSL https://downloads.cursor.com/origin/install.sh | sh`, then run `origin auth login`.", issues: false),
        .init(id: "gitlab", name: "GitLab", probe: "glab --version | head -1", hint: "Install the GitLab command-line tool (`glab`) from https://gitlab.com/gitlab-org/cli or your package manager (for example `brew install glab`).", issues: false),
        .init(id: "gitcafe", name: "GitCafe", probe: "cafe --version", hint: "Install the GitCafe CLI with `bun install -g @gitcafe/cli`, then run `cafe auth login --host https://git.cafe/api`.", issues: false),
        .init(id: "forgejo", name: "Forgejo / Gitea", probe: "fj --version || tea --version", hint: "Install `fj` 0.6 or later from https://codeberg.org/forgejo-contrib/forgejo-cli and run `fj --host <server-url> auth add-token`.", issues: false),
        .init(id: "bitbucket", name: "Bitbucket", probe: "bb --version", hint: "Install a Bitbucket CLI and sign in, or set an app password on the server.", issues: false),
        .init(id: "azure", name: "Azure DevOps", probe: "az --version | head -1", hint: "Install the Azure CLI (`brew install azure-cli`) and the azure-devops extension, then run `az login`.", issues: false),
        .init(id: "linear", name: "Linear", probe: nil, hint: "Link Linear issues to threads by pasting an issue URL in a thread. An API key on the server enables search.", issues: true),
        .init(id: "jira", name: "Jira", probe: nil, hint: "Link Jira issues to threads by pasting an issue URL in a thread. A Jira API token on the server enables search.", issues: true),
    ]

    var body: some View {
        SScopeBar(projectId: $scopeProject, projects: store.shell?.projects ?? [], environmentName: "All environments")
        SSection("Repositories") {
            SRow("Automatically pull", "Keeps the default branch current when the checkout has no local changes or commits. Projects can override it.") {
                SSwitch(isOn: $autoPull, label: "Default automatic pull")
            }
            SRow("Remove agent credits when merging", "Remove recognized agent credit lines from merge and squash messages on hosts that support it, keeping human co-authors. Includes auto-merge. Excludes merge queues, stack merges, and existing commits.") {
                SSwitch(isOn: $removeCredits, label: "Remove agent credits when merging")
            }
            SRow("Default merge method", "Pull requests start with this method. Last selected reuses whatever you chose most recently on this device.") {
                SPicker(value: $mergeMethod, options: [("last", "Last selected"), ("squash", "Squash and merge"), ("merge", "Create a merge commit"), ("rebase", "Rebase and merge")], width: 160, label: "Default pull request merge method")
            }
        }
        SSection("Version Control", accessory: {
            SIconButton(icon: "refresh-cw", label: "Rescan server environment") { Task { await scan() } }
                .accessibilityLabel("Rescan server environment")
        }) {
            SRow("Git", gitVersion) {
                HStack(spacing: 8) {
                    SMuted(gitVersion.hasPrefix("git version") ? "Available" : "Missing")
                    SSwitch(isOn: $gitEnabled, label: "Git availability")
                }
            }
            SRow("Jujutsu", "Support for Jujutsu is coming soon.") { SMuted("Coming Soon") }
        }
        SSection("Source control providers", accessory: {
            Button { hideAccounts.toggle() } label: { Image(systemName: hideAccounts ? "eye.slash" : "eye") }
                .buttonStyle(.plain).accessibilityLabel("Toggle source control account visibility")
        }) {
            ForEach(Self.hosts.filter { !$0.issues }) { h in hostRow(h) }
        }
        SSection("Issue trackers") {
            ForEach(Self.hosts.filter(\.issues)) { h in hostRow(h) }
        }
        SSection("Commits & pull requests") {
            SRow("Commit and pull request writing", commitWriting == "custom" ? "Your instructions shape commit messages and pull request titles and descriptions." : "Commit messages and pull request titles and descriptions match each project's history.") {
                SPicker(value: Binding(get: { commitWriting == "custom" ? "custom" : "repo_conventions" }, set: { commitWriting = $0 }),
                        options: [("repo_conventions", "Repository conventions"), ("custom", "Custom instructions")], width: 200, label: "Commit and pull request writing")
            }
            if commitWriting == "custom" {
                SBlock { STextArea(placeholder: "Write the instructions each selected environment should use.", text: $commitInstructions, label: "Custom commit and pull request instructions") }
            }
            SRow("Review guides (beta)", "Add a Guide tab to pull requests. An agent explains the changes and points out decisions that need review.") {
                SSwitch(isOn: $reviewGuides, label: "Review guides")
            }
            SAdvanced {
                SRow("Follow pull request templates", "Use the repository's pull request template when it has one.") {
                    SSwitch(isOn: $followTemplates, label: "Follow pull request templates")
                }
                SStackRow(title: "Source control writer model", detail: "Model for commit messages, pull request text, and branch or bookmark names. When disabled, use the text generation model configured for this environment.", accessory: {
                    SSwitch(isOn: $writerModelOn, label: "Use a separate source control writer model")
                }) {
                    if writerModelOn { SModelPicker(store: store, value: $writerModel, width: 280, label: "Source control writer model") }
                }
                if reviewGuides {
                    SStackRow(title: "Review guide model", detail: "Must be a coding agent: it reads the pull request over many steps. Off uses the writer model, or Codex or Claude if that model is a text generator.", accessory: {
                        SSwitch(isOn: $reviewModelOn, label: "Use a separate review guide model")
                    }) {
                        if reviewModelOn { SModelPicker(store: store, value: $reviewModel, width: 280, label: "Review guide model") }
                    }
                    SStackRow("Review guide instructions", "Your preferences for review guides: what to show first, dwell on, or skip. The guide's format and coverage stay the same.") {
                        STextArea(placeholder: "Review guide instructions", text: $reviewInstructions, height: 80, label: "Review guide instructions")
                    }
                }
            }
        }
        Color.clear.frame(height: 1).task { await scan() }
            // Review guide settings drive the daemon's engine (T3 server settings).
            .task(id: "\(reviewGuides)|\(reviewModelOn)|\(reviewModel)|\(writerModelOn)|\(writerModel)|\(reviewInstructions)") {
                try? await Task.sleep(for: .milliseconds(400))
                await ReviewGuidePrefsSync.push(store)
            }
    }

    private func hostRow(_ h: SourceHost) -> some View {
        let status = probes[h.id]
        let available = status.map { !$0.isEmpty } ?? false
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(h.name).font(.system(size: 14, weight: .medium)).foregroundStyle(T3.textStrong(scheme))
                    if h.issues {
                        SMuted("Links issues to threads.")
                    } else if let status, !status.isEmpty {
                        SMuted(hideAccounts ? status.components(separatedBy: "\n").first ?? status : status)
                    } else {
                        SMuted(status == nil ? "Checking…" : "Not available on this server: \(h.hint)")
                    }
                }
                Spacer()
                Button {
                    if expanded.contains(h.id) { expanded.remove(h.id) } else { expanded.insert(h.id) }
                } label: { Image(systemName: expanded.contains(h.id) ? "chevron.up" : "chevron.down") }
                    .buttonStyle(.plain).accessibilityLabel("Toggle \(h.name) details")
                if !h.issues {
                    SSwitch(isOn: Binding(
                        get: { UserDefaults.standard.object(forKey: Pref.offerHost(h.id)) as? Bool ?? (h.id == "github") },
                        set: { UserDefaults.standard.set($0, forKey: Pref.offerHost(h.id)) }
                    ), label: "Offer \(h.name) when adding or publishing a project")
                }
            }
            if expanded.contains(h.id) {
                SourceHostDetails(host: h, status: status ?? "", hideAccounts: hideAccounts)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
    }

    private func scan() async {
        gitVersion = (await SettingsShell.capture("git --version")).output.trimmingCharacters(in: .whitespacesAndNewlines)
        for h in Self.hosts {
            guard let probe = h.probe else { probes[h.id] = ""; continue }
            let r = await SettingsShell.capture(probe)
            probes[h.id] = r.status == 0 ? r.output.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        }
    }
}

// ── Worktrees ──

struct WorktreesSettingsPage: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    @Binding var scopeProject: String
    @AppStorage(Pref.worktreeLocation) private var location = ""
    @AppStorage(Pref.worktreeFromRemote) private var fromRemote = true
    @AppStorage(Pref.worktreeSubmodules) private var submodules = "recursive"
    @AppStorage(Pref.worktreeBranchInstructions) private var branchInstructions = ""
    @AppStorage(Pref.worktreeSettledDays) private var settledDays = -1
    @AppStorage(Pref.worktreeDeleteUnchanged) private var deleteUnchanged = false
    @AppStorage(Pref.worktreeKeepWhen) private var keepWhen = "uncommitted-changes"
    @AppStorage(Pref.worktreeBranchNaming) private var naming = "static"
    @AppStorage(Pref.worktreeBranchPrefix) private var prefix = "fondation/"
    @AppStorage(Pref.worktreeDeleteWithThreads) private var deleteWithThreads = true
    @AppStorage(Pref.worktreeDeleteMerged) private var deleteMerged = false
    @AppStorage(Pref.worktreeKeepDirty) private var keepDirty = true
    @State private var cleanupTick = 0

    var body: some View {
        let days = store.serverBinding(\.worktreeCleanupAfterDays, fallback: 14)
        SScopeBar(projectId: $scopeProject, projects: store.shell?.projects ?? [], environmentName: "All environments")
        SSection("Creation") {
            SRow("Worktree location", "Folder where new worktrees are created, on any drive, such as ~/worktrees. Existing worktrees stay where they are. Leave empty to use the project's .fondation-worktrees folder.") {
                STextField(placeholder: "Default", text: $location, width: 176)
                    .accessibilityLabel("Worktree location")
                    .contextMenu {
                        Button("Choose Folder…") {
                            let panel = NSOpenPanel()
                            panel.canChooseDirectories = true
                            panel.canChooseFiles = false
                            panel.canCreateDirectories = true
                            if panel.runModal() == .OK, let u = panel.url { location = (u.path as NSString).abbreviatingWithTildeInPath }
                        }
                    }
            }
            SRow("Start from remote", "Uses the latest commit of the base branch's tracked remote branch, even if its name differs. Otherwise uses the same-named branch on origin. Uses your local branch if that remote branch is missing.") {
                SSwitch(isOn: $fromRemote, label: "Start new worktrees from remote by default")
            }
            SAdvanced {
                SRow("Submodules", "How new worktrees populate git submodules. Projects and their t3.json can override it.") {
                    SPicker(value: $submodules, options: [("recursive", "Recursive"), ("top-level", "Top level only"), ("none", "Skip")], width: 160, label: "Submodules")
                        // Le daemon lit settings.worktreeSubmodules quand il crée un worktree.
                        .onChange(of: submodules) { _, v in
                            Task { await store.putKV("settings.worktreeSubmodules", json: (try? JSONEncoder().encode(v)) ?? Data()) }
                        }
                        .task {
                            if let d = await store.fetchKV("settings.worktreeSubmodules"),
                               let v = try? JSONDecoder().decode(String.self, from: d), v != submodules { submodules = v }
                        }
                }
            }
        }
        SSection("Branches") {
            SRow("Worktree branch naming", "Choose how new worktree branches are named from your first message.") {
                SPicker(value: Binding(get: { naming == "generated" ? "semantic" : naming }, set: { naming = $0 }),
                        options: [("static", "Static prefix"), ("semantic", "Semantic prefix"), ("custom", "Custom instructions")], width: 176, label: "Worktree branch naming")
            }
            if naming == "custom" {
                SStackRow("Branch naming instructions", "Appended to the naming prompt. The model returns the complete branch name; no prefix or suffix is added.") {
                    STextArea(placeholder: "Use julius/ followed by the issue ID and a short description.", text: $branchInstructions, height: 88, label: "Branch naming instructions")
                }
            } else {
                SRow("Branch prefix", "For example, fd or fd/ produces fd/add-search. Leave empty for no prefix.") {
                    STextField(placeholder: "No prefix", text: $prefix, width: 176).accessibilityLabel("Branch prefix")
                }
            }
        }
        SSection("Cleanup") {
            if !scopeProject.isEmpty {
                SRow("Automatic worktree cleanup", cleanupMode == "off" ? "Keep this project's worktrees until you delete them manually." : cleanupMode == "custom" ? "Use these rules for this project." : "Use each machine's worktree cleanup settings.") {
                    SPicker(value: cleanupModeBinding, options: [("inherit", "Inherit"), ("custom", "Custom"), ("off", "Off")], width: 120, label: "Automatic worktree cleanup")
                }
            }
            if scopeProject.isEmpty || cleanupMode == "custom" {
            SRow("Delete worktrees with deleted threads", "Remove unused worktrees when active or archived threads are deleted. Worktrees with local changes are kept.") {
                SSwitch(isOn: $deleteWithThreads, label: "Delete worktrees with deleted threads")
            }
            SRow("Delete merged worktrees", "Remove worktrees whose pull request is merged and whose commits are included in the default branch.") {
                SSwitch(isOn: $deleteMerged, label: "Delete merged worktrees")
            }
            SRow("Delete inactive worktrees", "Remove worktrees after their threads have been inactive for this many days. Branches and thread history are kept.") {
                HStack(spacing: 8) {
                    if days.wrappedValue > 0 {
                        SStepper(value: Binding(get: { Int(days.wrappedValue) }, set: { days.wrappedValue = UInt32(max(1, $0)) }), range: 1...365, label: "days")
                    } else {
                        Text("Off").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                    }
                    SSwitch(isOn: Binding(get: { days.wrappedValue > 0 }, set: { days.wrappedValue = $0 ? 14 : 0 }), label: "Delete inactive worktrees")
                }
            }
            SAdvanced {
                SRow("Delete settled worktrees", "Remove worktrees this many days after their thread settles. Set 0 days to remove them at the next cleanup. Branches and thread history are kept.") {
                    HStack(spacing: 8) {
                        if settledDays >= 0 {
                            SStepper(value: $settledDays, range: 0...365, label: "Delete settled worktrees", unit: "days")
                        } else {
                            Text("Off").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                        }
                        SSwitch(isOn: Binding(get: { settledDays >= 0 }, set: { settledDays = $0 ? 7 : -1 }), label: "Delete settled worktrees")
                    }
                }
                SRow("Delete unchanged worktrees", "Remove worktrees with no commits beyond the default branch.") {
                    SSwitch(isOn: $deleteUnchanged, label: "Delete unchanged worktrees")
                }
                SRow("Keep worktrees with local changes", "Keeps edits and untracked files. Deletes ignored files, including .env.") {
                    SPicker(value: Binding(get: { keepDirty ? keepWhen : "uncommitted-changes" }, set: { keepWhen = $0; keepDirty = true }),
                            options: [("any-local-files", "Any local files"), ("uncommitted-changes", "Uncommitted changes"), ("tracked-changes", "Edited tracked files")], width: 192, label: "Keep worktrees with local changes")
                }
            }
            }
        }
    }

    /// Mode de nettoyage par projet (T3 `worktreeCleanup.mode` : inherit / custom / off), visible seulement avec un projet choisi.
    private var cleanupKey: String { "pref.wt.cleanupMode.\(scopeProject)" }
    private var cleanupMode: String { cleanupTick >= 0 ? (UserDefaults.standard.string(forKey: cleanupKey) ?? "inherit") : "inherit" }
    private var cleanupModeBinding: Binding<String> {
        Binding(get: { cleanupMode }, set: { UserDefaults.standard.set($0, forKey: cleanupKey); cleanupTick += 1 })
    }
}

// ── Environments ──

struct EnvironmentsSettingsPage: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    @AppStorage(Pref.environmentsView) private var view = "map"
    @AppStorage(Pref.linkedEnvironments) private var linkedEnvironments = false
    @State private var adding = ProcessInfo.processInfo.environment["FONDATION_SETTINGS_SHEET"] == "addenv"
    @State private var pairURI = ""
    @State private var find = ""
    @State private var zoom: CGFloat = 1
    @State private var help = false
    @State private var toRemove: PeerLink?
    @AppStorage("pref.env.loadBalancing") private var loadBalancing = false
    @AppStorage("pref.env.loadWeights") private var loadWeightsJSON = "{}"
    @AppStorage("pref.env.prRouting") private var prRoutingJSON = "{}"

    var body: some View {
        HStack(spacing: 4) {
            SText(text: "Environments", size: 16, weight: .semibold, lineHeight: 24).foregroundStyle(SettingsColors.strong(scheme))
            HStack(spacing: 1) {
                segment("Map", "map")
                segment("List", "list")
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Show environments as")
            .padding(2)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(scheme == .dark ? Color.white.opacity(0.044) : Color.black.opacity(0.04)))
            Spacer()
            SGhostButton("Add environment", icon: "plus") { pairURI = ""; adding = true }
        }
        .frame(height: 28)
        .padding(.leading, 16)
        .padding(.trailing, 16)
        .padding(.bottom, 10)
        VStack(spacing: 0) {
            if view == "map" { mapView } else { listView }
        }
        .padding(1)
        .background(SettingsColors.card(scheme))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .sBorder(SettingsColors.cardBorder(scheme), radius: 12)
        .padding(.bottom, 32)
        .sheet(isPresented: $adding) { AddEnvironmentSheet(store: store) { adding = false } }
        .confirmationDialog("Unlink \(toRemove?.name ?? "")?", isPresented: Binding(get: { toRemove != nil }, set: { if !$0 { toRemove = nil } }), titleVisibility: .visible) {
            Button("Unlink", role: .destructive) {
                if let p = toRemove { Task { await store.deletePeer(p.environmentId) } }
                toRemove = nil
            }
        } message: { Text("This machine will no longer reach that environment until it is paired again.") }
        .task { await store.refreshAdminData() }
        SavedEnvironmentsSection(store: store)
        if machines.count >= 2 {
            loadBalancingSection
            prSharingSection
        }
    }

    private var machines: [(id: String, name: String, status: String, detail: String, peer: PeerLink?)] {
        var list: [(String, String, String, String, PeerLink?)] = []
        if let e = store.shell?.environment {
            list.append((e.environmentId, e.name, store.isConnected ? "In use" : "Offline", "This device · \(e.hostname) · \(e.os) \(e.arch)", nil))
        }
        for p in store.peers {
            list.append((p.environmentId, p.name, p.status == "connected" ? "In use" : p.status == "paired" ? "Standby" : "Offline", p.endpoint, p))
        }
        // FONDATION_SETTINGS_PEERS=1 : machine liée fictive pour les preuves (le daemon de démo n'a aucun pair).
        if ProcessInfo.processInfo.environment["FONDATION_SETTINGS_PEERS"] == "1" {
            list.append(("env_studio", "Studio Mac", "Standby", "studio.local:7433", nil))
        }
        let q = find.lowercased()
        return list.filter { q.isEmpty || $0.1.lowercased().contains(q) }.map { (id: $0.0, name: $0.1, status: $0.2, detail: $0.3, peer: $0.4) }
    }

    private var listView: some View {
        VStack(spacing: 0) {
            if !linkedEnvironments {
                SRow("Linked environments is off", "Turn it on in Labs so agents can work across machines.") {
                    SButton("Turn on") { linkedEnvironments = true }
                }
                Rectangle().fill(SettingsColors.divider(scheme)).frame(height: 1)
            }
            ForEach(machines, id: \.id) { m in
                SRow(m.name, m.detail) {
                    HStack(spacing: 8) {
                        Circle().fill(m.status == "In use" ? T3.added : m.status == "Standby" ? T3.working : T3.removed).frame(width: 7, height: 7)
                        SMuted(m.status)
                        if let p = m.peer {
                            Button { toRemove = p } label: { Image(systemName: "link.badge.plus").symbolVariant(.slash) }
                                .buttonStyle(.plain).accessibilityLabel("Unlink \(p.name)")
                        }
                    }
                }
            }
            SRow("\(machines.count) machine\(machines.count == 1 ? "" : "s")")
        }
    }

    private func segment(_ title: String, _ value: String) -> some View {
        Button { view = value } label: {
            Text(title).font(SFont.ui(14, .medium))
                .foregroundStyle(view == value ? SettingsColors.strong(scheme) : SettingsColors.muted(scheme))
                .padding(.horizontal, 10)
                .frame(height: 24)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(view == value ? (scheme == .dark ? Color.white.opacity(0.08) : Color.white) : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private static let inUse = T3.hex(0x00BC7D)
    private var band: Color { scheme == .dark ? Color.black.opacity(0.5) : Color.black.opacity(0.03) }
    private var hairline: Color { scheme == .dark ? Color.white.opacity(0.04) : Color.black.opacity(0.06) }
    private var nodeBg: Color { scheme == .dark ? T3.hex(0x111111) : T3.hex(0xFFFFFF) }

    private var mapView: some View {
        let ms = machines
        let local = ms.first
        return VStack(spacing: 0) {
            HStack(spacing: 0) {
                HStack(spacing: 0) {
                    LucideIcon(name: "search", size: 16).foregroundStyle(SettingsColors.strong(scheme)).padding(.leading, 9)
                    TextField("", text: $find, prompt: Text("Find a machine").foregroundColor(SettingsColors.muted(scheme)))
                        .textFieldStyle(.plain).font(SFont.ui(14)).foregroundStyle(SettingsColors.strong(scheme))
                        .accessibilityLabel("Find a machine on the map")
                        .padding(.leading, 6)
                }
                .frame(width: 192, height: 28)
                .sField()
                Spacer()
                SIconButton(icon: "circle-question-mark", label: "How to use the map") { help.toggle() }
                    .popover(isPresented: $help) {
                        Text("This device sits on the left, linked environments on the right. Zoom with the buttons.")
                            .font(SFont.ui(12)).padding(12).frame(width: 260)
                    }
            }
            .padding(.horizontal, 12)
            .frame(height: 40)
            .background(band)
            Rectangle().fill(hairline).frame(height: 1)
            ZStack(alignment: .topLeading) {
                Canvas { ctx, size in
                    let step: CGFloat = 27.5
                    var y: CGFloat = 21
                    while y < size.height {
                        var x: CGFloat = 8
                        while x < size.width {
                            ctx.fill(Path(ellipseIn: CGRect(x: x, y: y, width: 1, height: 1)), with: .color(Color.white.opacity(0.09)))
                            x += step
                        }
                        y += step
                    }
                }
                Group {
                    Text("This app").font(SFont.ui(11, .medium)).foregroundStyle(SettingsColors.muted(scheme))
                        .offset(x: 104, y: 35)
                    Text("Environments").font(SFont.ui(11, .medium)).foregroundStyle(SettingsColors.muted(scheme))
                        .offset(x: 534, y: 35)
                    Rectangle().fill(Self.inUse).frame(width: 260, height: 1.75).offset(x: 274, y: 106)
                    HStack(spacing: 10) {
                        LucideIcon(name: "monitor", size: 18).foregroundStyle(SettingsColors.muted(scheme))
                        Text("Fondation").font(SFont.ui(12, .semibold)).foregroundStyle(SettingsColors.strong(scheme))
                    }
                    .padding(.horizontal, 17)
                    .frame(width: 170, height: 51, alignment: .leading)
                    .background(Capsule().fill(nodeBg))
                    .overlay(Capsule().strokeBorder(SettingsColors.strong(scheme).opacity(0.25), lineWidth: 1))
                    .offset(x: 104, y: 81)
                    Text("This device").font(SFont.ui(11, .medium)).foregroundStyle(SettingsColors.strong(scheme))
                        .frame(width: 101, height: 21)
                        .background(Capsule().fill(scheme == .dark ? Color.black : Color.white))
                        .overlay(Capsule().strokeBorder(Self.inUse.opacity(0.7), lineWidth: 1))
                        .offset(x: 403, y: 96)
                    if let m = local {
                        HStack(alignment: .center, spacing: 9) {
                            ZStack(alignment: .bottomTrailing) {
                                LucideIcon(name: "laptop", size: 16).foregroundStyle(SettingsColors.strong(scheme).opacity(0.8))
                                    .frame(width: 28, height: 28)
                                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.03)))
                                Circle().fill(m.status == "In use" ? Self.inUse : SettingsColors.muted(scheme))
                                    .frame(width: 8, height: 8)
                                    .overlay(Circle().strokeBorder(nodeBg, lineWidth: 2).frame(width: 12, height: 12))
                                    .offset(x: -2, y: 3)
                            }
                            VStack(alignment: .leading, spacing: 0) {
                                Text(m.name).font(SFont.ui(12, .semibold)).foregroundStyle(SettingsColors.strong(scheme)).lineLimit(2)
                                Text(linkedEnvironments ? m.status : "Linked environments is off").font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme)).lineLimit(1)
                            }
                            .frame(width: 138, alignment: .leading)
                        }
                        .padding(.horizontal, 12)
                        .frame(width: 207, height: 78, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 8).fill(nodeBg))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(SettingsColors.strong(scheme).opacity(0.2), lineWidth: 1))
                        .offset(x: 534, y: 68)
                        .accessibilityLabel("\(m.name), \(m.status)")
                    }
                }
                .scaleEffect(zoom, anchor: .center)
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .frame(height: 179)
            .background(band)
            .clipped()
            Rectangle().fill(hairline).frame(height: 1)
            HStack(spacing: 12) {
                legend("In use") { Rectangle().fill(Self.inUse).frame(width: 18, height: 2) }
                legend("Standby") { Rectangle().fill(SettingsColors.muted(scheme).opacity(0.6)).frame(width: 18, height: 1.25) }
                legend("Offline") {
                    Path { p in p.move(to: CGPoint(x: 0, y: 1)); p.addLine(to: CGPoint(x: 18, y: 1)) }
                        .stroke(SettingsColors.muted(scheme).opacity(0.6), style: StrokeStyle(lineWidth: 1.25, dash: [4, 4]))
                        .frame(width: 18, height: 2)
                }
                legend("Link") {
                    Path { p in p.move(to: CGPoint(x: 0, y: 2.5)); p.addLine(to: CGPoint(x: 22, y: 0)); p.addLine(to: CGPoint(x: 22, y: 5)); p.closeSubpath() }
                        .fill(SettingsColors.strong(scheme).opacity(0.7))
                        .frame(width: 22, height: 5)
                }
                Spacer()
                HStack(spacing: 4) {
                    SIconButton(icon: "minus", label: "Zoom out") { zoom = max(0.5, zoom - 0.25) }
                    SIconButton(icon: "plus", label: "Zoom in") { zoom = min(2.5, zoom + 0.25) }
                    SIconButton(icon: "maximize", label: "Fit the map to view") { zoom = 1 }
                }
                .padding(2)
                .background(RoundedRectangle(cornerRadius: 8).fill(nodeBg.opacity(0.9)))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.white.opacity(0.048), lineWidth: 1))
            }
            .padding(.horizontal, 12)
            .frame(height: 38)
            .background(band)
            Rectangle().fill(hairline).frame(height: 1)
            VStack(alignment: .leading, spacing: 0) {
                SText(text: "\(ms.count) machine\(ms.count == 1 ? "" : "s")", size: 14, weight: .medium, lineHeight: 20)
                    .foregroundStyle(SettingsColors.strong(scheme))
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .padding(.horizontal, 16)
            .padding(.top, 13)
            .frame(height: 80, alignment: .top)
        }
    }

    // ── Load balancing / Pull request sharing (T3 ConnectionsSettings : affichés à partir de 2 environnements) ──

    private static let loadOptions: [(Int, String)] = [(100, "Prefer"), (50, "Normal"), (25, "Less often"), (0, "Manual only")]
    private var loadWeights: [String: Int] { PrefJSON.decode(loadWeightsJSON, as: [String: Int].self) ?? [:] }
    private var prRouting: [String: String] { PrefJSON.decode(prRoutingJSON, as: [String: String].self) ?? [:] }

    private func bucket(_ w: Int?) -> Int {
        guard let w, w != 50 else { return 50 }
        return w == 0 ? 0 : w < 50 ? 25 : 100
    }

    private var loadSummary: String {
        guard loadBalancing else { return "Off" }
        let parts = machines.compactMap { m -> String? in
            switch bucket(loadWeights[m.id]) {
            case 100: return "\(m.name) prefer"
            case 25: return "\(m.name) less often"
            case 0: return "\(m.name) manual only"
            default: return nil
            }
        }
        return parts.joined(separator: " · ")
    }

    private var prSummary: String {
        let rw = machines.filter { prRouting[$0.id] == "read-write" }.map(\.name)
        let r = machines.filter { prRouting[$0.id] == "read" }.map(\.name)
        var parts: [String] = []
        if !rw.isEmpty { parts.append("\(rw.joined(separator: ", ")) read and act") }
        if !r.isEmpty { parts.append("\(r.joined(separator: ", ")) read PRs") }
        return parts.isEmpty ? "Off" : parts.joined(separator: " · ")
    }

    private var loadBalancingSection: some View {
        SSection("Load balancing") {
            SRow("Automatically balance load", loadSummary) {
                SSwitch(isOn: $loadBalancing, label: "Automatically balance load")
            }
            SRow("", "New threads in shared projects start on the machine with the most free CPU and memory, weighted by each machine's preference.")
            ForEach(machines, id: \.id) { m in
                SRow(m.name, m.detail) {
                    SPicker(value: Binding(get: { String(bucket(loadWeights[m.id])) },
                                           set: { v in var d = loadWeights; d[m.id] = Int(v) ?? 50; loadWeightsJSON = PrefJSON.encode(d) }),
                            options: Self.loadOptions.map { (String($0.0), $0.1) }, width: 128, label: "\(m.name) load preference")
                    .disabled(!loadBalancing)
                }
            }
        }
    }

    private var prSharingSection: some View {
        SSection("Pull request sharing", subtitle: prSummary) {
            SRow("", "Machines you trust here can read PR data through each other's source control access. Enable both machines. Read and act may use broader permissions than the machine that owns them. This applies only to this device.")
            ForEach(machines, id: \.id) { m in
                SRow(m.name, m.detail) {
                    SPicker(value: Binding(get: { prRouting[m.id] ?? "off" },
                                           set: { v in var d = prRouting; d[m.id] = v; prRoutingJSON = PrefJSON.encode(d) }),
                            options: [("off", "Off"), ("read", "Read PRs"), ("read-write", "Read and act")], width: 128, label: "\(m.name) pull request routing")
                }
            }
        }
    }

    private func legend<S: View>(_ title: String, @ViewBuilder sample: () -> S) -> some View {
        HStack(spacing: 6) {
            sample()
            Text(title).font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme))
        }
    }

    private var addSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add environment").font(.system(size: 16, weight: .semibold))
            Text("Paste the pairing link of another machine (Settings > Sharing & access > Create link on that machine).")
                .font(.system(size: 12.5)).foregroundStyle(.secondary)
            STextField(placeholder: "fondation://pair?env=…&endpoint=…&pk=…", text: $pairURI, width: 440, mono: true)
            HStack {
                Spacer()
                SButton("Cancel") { adding = false }
                SButton("Link", prominent: true) {
                    if let p = parse(pairURI) {
                        Task { await store.upsertPeer(environmentId: p.env, name: p.name, endpoint: p.endpoint, hostPubkeyB64: p.pk) }
                        adding = false
                    } else { NSSound.beep() }
                }
            }
        }
        .padding(20)
    }

    private func parse(_ uri: String) -> (env: String, endpoint: String, pk: String, name: String)? {
        guard let comps = URLComponents(string: uri.trimmingCharacters(in: .whitespaces)), comps.scheme == "fondation" else { return nil }
        let q = Dictionary((comps.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
        guard let env = q["env"], let ep = q["endpoint"] else { return nil }
        let host = URL(string: ep)?.host ?? env
        return (env, ep, q["pk"] ?? "", q["name"] ?? host)
    }
}

// ── Sharing & access ──

struct SharingSettingsPage: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    @AppStorage(Pref.previewTunnel) private var previewTunnel = false
    @State private var showClients = false
    @State private var showLink = ProcessInfo.processInfo.environment["FONDATION_SETTINGS_SHEET"] == "createlink"
    @State private var copied = ""

    private var mcpURL: String { store.baseURL.appendingPathComponent("mcp").absoluteString }

    /// T3 : « 2 clients · 1 pairing link » (le lien d'appairage actif compte à part).
    private var clientsSummary: String {
        let c = "\(store.peers.count) client\(store.peers.count == 1 ? "" : "s")"
        return store.pairingInfo == nil ? c : c + " · 1 pairing link"
    }

    var body: some View {
        let env = store.shell?.environment
        let envId = env?.environmentId ?? "local"
        SSection(EnvPrefs.displayName(envId, fallback: env?.name ?? "This Mac"), icon: AnyView(LucideIcon(name: EnvPrefs.lucide(envId), size: 16).foregroundStyle(SettingsColors.strong(scheme))), accessory: {
            ThisMachineMenu(envId: envId, currentName: env?.name ?? "This Mac")
        }) {
            SRow("Version", "\(env?.daemonVersion ?? "?") · \(store.baseURL.absoluteString)") {
                SMuted(store.isConnected ? "Up to date" : "Offline")
            }
            SharingAccessRows(store: store)
            SRow("Network access", (store.settings?.enableQuicTransport ?? false)
                 ? "Other devices on your network or Tailscale can pair over QUIC (port \(store.settings?.quicPort ?? 7434)). Restart the daemon to apply."
                 : "Only this machine can connect. Turn on to let paired phones and tablets connect; restart the daemon to apply.") {
                SSwitch(isOn: store.serverBinding(\.enableQuicTransport, fallback: false), label: "Enable network access")
            }
            SRow("MCP URL", "Give this URL to an agent running on this machine: \(mcpURL)") {
                SButton(copied == "mcp" ? "Copied" : "Copy") { SettingsShell.copy(mcpURL); copied = "mcp" }
            }
            SRow("Preview tunnel", "Lets other devices open this machine's local servers: browser tabs loaded on the device, Open on this device, and port forwarding. Off: browser tabs stream from this machine.") {
                SSwitch(isOn: $previewTunnel, label: "Allow the preview tunnel")
            }
            SDetailsRow(title: "Permissions") {
                SRow("Require approval for new devices", "Ask on this Mac before a newly paired device can connect.") {
                    SSwitch(isOn: store.serverBinding(\.requireDeviceApproval, fallback: false), label: "Require approval for new devices")
                }
            }
        }
        HStack(spacing: 8) {
            Button { showClients.toggle() } label: {
                HStack(spacing: 8) {
                    LucideIcon(name: "chevron-right", size: 16).foregroundStyle(SettingsColors.muted(scheme))
                        .rotationEffect(.degrees(showClients ? 90 : 0))
                    Text("Authorized clients").font(SFont.ui(14, .medium)).foregroundStyle(SettingsColors.strong(scheme))
                    Text(clientsSummary).font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                    Spacer(minLength: 0)
                }
                .frame(height: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Authorized clients \(clientsSummary)")
            SSmallButton(copied == "mcpcfg" ? "Copied" : "Use in another app (MCP)", icon: "plug") {
                SettingsShell.copy("{\n  \"mcpServers\": {\n    \"fondation\": { \"type\": \"http\", \"url\": \"\(mcpURL)\" }\n  }\n}")
                copied = "mcpcfg"
            }
            SConfirmSmall(
                title: "Revoke others",
                confirmTitle: "Revoke every other client?",
                message: "All \(store.peers.count) paired devices lose access and must pair again.",
                confirmLabel: "Revoke"
            ) {
                Task { for p in store.peers { await store.deletePeer(p.environmentId) } }
            }
            .disabled(store.peers.isEmpty)
            SSmallButton("Create link", icon: "plus", prominent: true) { showLink = true }
        }
        .padding(.horizontal, 16)
        .frame(height: 44)
        .padding(1)
        .background(SettingsColors.card(scheme))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .sBorder(SettingsColors.cardBorder(scheme), radius: 12)
        .sheet(isPresented: $showLink) { CreateLinkSheet(store: store) { showLink = false } }
        .task { await store.refreshAdminData() }
        if showClients {
            VStack(alignment: .leading, spacing: 6) {
                if store.peers.isEmpty { Text("No paired clients.").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme)) }
                ForEach(store.peers) { p in
                    HStack {
                        Text(p.name).font(SFont.ui(13)).foregroundStyle(SettingsColors.strong(scheme))
                        Spacer()
                        SConfirmSmall(title: "Revoke", confirmTitle: "Revoke \(p.name)?", message: "This device loses access and must pair again.", confirmLabel: "Revoke") {
                            Task { await store.deletePeer(p.environmentId) }
                        }
                    }
                }
            }
            .padding(.horizontal, 16).padding(.top, 10)
        }
    }

    private var pairingSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Pair a device").font(.system(size: 16, weight: .semibold))
            if let pair = store.pairingInfo {
                HStack(alignment: .top, spacing: 20) {
                    QRCodeView(payload: pair.uri).frame(width: 180, height: 180)
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Scan with Fondation on iPhone or iPad, or paste the link in Add environment on another Mac.")
                            .font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
                        Text("Fingerprint \(pair.fingerprint)").font(.system(size: 12, design: .monospaced)).foregroundStyle(.secondary)
                        SButton("Copy pairing link") { SettingsShell.copy(pair.uri) }
                    }
                }
            } else {
                ProgressView()
            }
            HStack { Spacer(); SButton("Done") { showLink = false } }
        }
        .padding(20)
        .frame(width: 520)
    }
}

// ── Maintenance ──

struct MaintenanceSettingsPage: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    @Binding var scopeProject: String
    @AppStorage(Pref.providerUpdateChecks) private var updateChecks = true
    @AppStorage(Pref.continueAfterRestart) private var continueAfterRestart = true
    @AppStorage(Pref.backgroundProfile) private var profile = "balanced"
    @AppStorage(Pref.deleteBrowserArtifactsDays) private var artifactDays = 0
    @AppStorage(Pref.deleteLogsDays) private var logDays = 0
    @AppStorage(Pref.lastCleanup) private var lastCleanup = "0 removed, 0 kept"
    @State private var policy = false
    @State private var diagnostics = ProcessInfo.processInfo.environment["FONDATION_SETTINGS_SHEET"] == "diagnostics"

    var body: some View {
        SScopeBar(projectId: $scopeProject, projects: store.shell?.projects ?? [], environmentName: "All environments")
        SSection("Updates") {
            SRow("Provider update checks", "Check installed provider CLIs for newer available versions and fetch model catalog updates. When off, new models may not appear.") {
                SSwitch(isOn: $updateChecks, label: "Check provider versions")
            }
            SRow("Continue threads after restarts", "Automatically resume interrupted threads after an update, crash, or machine restart on the selected environments.") {
                SSwitch(isOn: $continueAfterRestart, label: "Continue threads after restarts")
            }
        }
        SSection("Background activity") {
            SRow("Background activity", "Pauses probes for idle clients, locked hosts, or low power mode.") {
                SPicker(value: $profile, options: [("performance", "Performance"), ("balanced", "Balanced"), ("saver", "Power saver")], width: 160, label: "Background activity profile")
            }
            .titleExtra {
                Button { policy.toggle() } label: {
                    LucideIcon(name: "info", size: 14).foregroundStyle(SettingsColors.muted(scheme)).frame(width: 20, height: 20).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Background policy details")
                .popover(isPresented: $policy) {
                    Text("Performance: probes never pause. Balanced: probes pause while no client is focused or the Mac is locked. Power saver: probes also pause in Low Power Mode and on battery.")
                        .font(.system(size: 12.5)).padding(12).frame(width: 300)
                }
            }
            SRow("Keep awake while agents work", "Stop the computer from going to sleep while agents are working, and let it sleep once they finish. Closing a laptop lid still puts it to sleep.") {
                SSwitch(isOn: store.serverBinding(\.keepAwakeWhileWorking, fallback: true), label: "Keep awake while agents work")
            }
        }
        SSection("Artifacts and logs") {
            daysRow("Delete old browser artifacts", "Delete saved browser captures after this many days. Older capture links will no longer open.", $artifactDays)
            daysRow("Delete old rotated logs", "Delete inactive rotated log files after this many days. Current logs are kept.", $logDays)
        }
        SSection("Cleanup") {
            SRow("Delete now", artifactDays == 0 && logDays == 0 ? "Turn on a cleanup rule to use this." : "Apply the cleanup rules above now, then compact the database.") {
                SConfirmButton(
                    title: "Delete now", destructive: false,
                    confirmTitle: "Delete old artifacts and logs now?",
                    message: "Removes browser captures older than \(artifactDays) days and rotated logs older than \(logDays) days on this Mac, then compacts the database.",
                    confirmLabel: "Delete"
                ) { Task { await cleanup() } }
                .disabled(artifactDays == 0 && logDays == 0)
            }
            SDisclosureRow(title: "Last run", value: lastCleanup) {
                SMuted("Removes browser captures and rotated logs older than the rules above, then compacts the database.")
            }
        }
        SSection("Diagnostics") {
            SRow("Diagnostics", "Inspect processes, resource use, and logs on this environment.") {
                SButton("View diagnostics") { diagnostics = true }
            }
        }
        .sheet(isPresented: $diagnostics) { diagnosticsSheet }
    }

    private func daysRow(_ title: String, _ detail: String, _ days: Binding<Int>) -> some View {
        SRow(title, detail) {
            HStack(spacing: 8) {
                if days.wrappedValue > 0 {
                    SStepper(value: days, range: 1...365, label: "days")
                } else {
                    SMuted("Off")
                }
                SSwitch(isOn: Binding(get: { days.wrappedValue > 0 }, set: { days.wrappedValue = $0 ? 30 : 0 }), label: title)
            }
        }
    }

    private var diagnosticsSheet: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Diagnostics").font(.system(size: 16, weight: .semibold))
            if let d = store.diagnostics {
                Group {
                    LabeledContent("Environment", value: d.environmentId)
                    LabeledContent("Memory", value: String(format: "%.1f MiB resident", Double(d.rssKb) / 1024))
                    LabeledContent("Database", value: String(format: "%.1f KiB · %d events", Double(d.dbSizeBytes) / 1024, d.totalEvents))
                    LabeledContent("Threads", value: "\(d.activeThreads) active · \(d.settledThreads) settled")
                    LabeledContent("Terminals", value: "\(d.openTerminals)")
                    LabeledContent("Schedules", value: "\(d.activeSchedules)")
                    LabeledContent("Uptime", value: "\(d.uptimeSecs / 60) min")
                }
                .font(.system(size: 13))
            } else {
                ProgressView()
            }
            Divider()
            DiagnosticsPanels(store: store)
            HStack {
                SButton("Reclaim space") { Task { await store.reclaimDatabaseSpace() } }
                SButton("Open logs") { NSWorkspace.shared.open(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs")) }
                Spacer()
                SButton("Done") { diagnostics = false }
            }
        }
        .padding(20)
        .frame(width: 720)
        .task { await store.refreshAdminData() }
    }

    /// Dossiers nettoyés : captures du navigateur intégré et logs tournés de Fondation.
    private func cleanup() async {
        let fm = FileManager.default
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!.appendingPathComponent("FondationUltra")
        let logs = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs")
        var removed = 0, kept = 0
        func sweep(_ dir: URL, days: Int, match: (URL) -> Bool) {
            guard days > 0, let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
            let cutoff = Date().addingTimeInterval(-Double(days) * 86400)
            for u in items where match(u) {
                let m = (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? Date()
                if m < cutoff, (try? fm.removeItem(at: u)) != nil { removed += 1 } else { kept += 1 }
            }
        }
        sweep(support.appendingPathComponent("BrowserArtifacts"), days: artifactDays) { _ in true }
        sweep(logs, days: logDays) { u in
            let n = u.lastPathComponent.lowercased()
            return n.contains("fondation") && (n.hasSuffix(".1") || n.hasSuffix(".gz") || n.range(of: #"\.\d+(\.log)?$"#, options: .regularExpression) != nil)
        }
        await store.reclaimDatabaseSpace()
        lastCleanup = "\(removed) removed, \(kept) kept · \(Date().formatted(date: .abbreviated, time: .shortened))"
    }
}

// ── Labs ──

struct LabsSettingsPage: View {
    @Bindable var store: FondationStoreViewModel
    @Binding var scopeProject: String
    @AppStorage(Pref.boringSidebar) private var boringSidebar = false
    @AppStorage(Pref.guestLinks) private var guestLinks = false
    @AppStorage(Pref.linkedEnvironments) private var linkedEnvironments = false
    @AppStorage(Pref.workflows) private var workflows = false
    @AppStorage(Pref.suggestNextPrompt) private var suggestNextPrompt = false
    @AppStorage(Pref.mcpGateway) private var mcpGateway = false
    @AppStorage(Pref.simlock) private var simlock = false
    @AppStorage(Pref.fastWorktreeCheckout) private var fastCheckout = false
    @AppStorage(Pref.agentFeedback) private var agentFeedback = "off"

    var body: some View {
        SScopeBar(projectId: $scopeProject, projects: store.shell?.projects ?? [], environmentName: "All environments")
        SSection("Beta") {
            SRow("Boring sidebar (group by project)", "Group sidebar threads into project folders. Pinned threads stay on top, and Snoozed and Settled stay below the folders.") {
                SSwitch(isOn: $boringSidebar, label: "Boring sidebar (group by project)")
            }
            SRow("Guest links", "Share a thread with a guest who watches it live in a browser and sends messages you approve. Needs network access in Sharing & access. Turning it off stops every guest link.") {
                SSwitch(isOn: $guestLinks, label: "Guest links")
            }
            SRow("Linked environments", "Let agents here work on your other machines, and theirs here. Turn it on for each machine, then link them in Environments. While off, nothing new starts over a link; running tasks finish.") {
                SSwitch(isOn: $linkedEnvironments, label: "Linked environments")
            }
            SRow("Workflows", "Run multi-step workflows from files in the workflows folder of this server's home. Open them from the command palette. While off, nothing in that folder runs; runs wait until it is on again.") {
                SSwitch(isOn: $workflows, label: "Workflows")
            }
            SRow("Suggest next prompt", "Show a predicted next message in the empty composer after a Claude or Codex turn. Tab uses it. Each is an extra cached request on your plan.") {
                SSwitch(isOn: $suggestNextPrompt, label: "Suggest next prompt")
            }
            SRow("MCP gateway", "Agents reach HTTP MCP servers through Fondation, which signs them in and keeps the sign-in out of the agent's config. Manage servers in Providers > MCP servers.") {
                SSwitch(isOn: $mcpGateway, label: "MCP gateway")
            }
            SRow("Simlock device hosts (alpha)", "Let the Device panel lease simulators and emulators from your own Simlock pool, added in Devices. An alpha that may change or break. Fondation never installs Simlock.") {
                SSwitch(isOn: $simlock, label: "Simlock device hosts")
            }
            SRow("Fast worktree checkout", "On a Mac, clone new worktrees from a checkout cached in the home folder instead of writing every file. Uses Git's normal checkout when it can't. Turning it off deletes the cache.") {
                SSwitch(isOn: $fastCheckout, label: "Fast worktree checkout")
            }
            .onChange(of: fastCheckout) { _, on in
                if !on {
                    let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!.appendingPathComponent("FondationUltra/worktree-cache")
                    try? FileManager.default.removeItem(at: cache)
                }
            }
            SRow("Agent feedback", "Let agents report problems they hit with Fondation's tools.") {
                SPicker(value: $agentFeedback, options: [("off", "Off"), ("ask", "When I ask"), ("always", "Automatic")], width: 160, label: "Agent feedback")
            }
        }
    }
}

// ── About ──

struct AboutSettingsPage: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    var onOpenWelcome: () -> Void
    @State private var copied = false
    @State private var showPairing = false
    @State private var sheetText: (String, String)?

    private var version: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] != nil ? AppVersion.display : (store.shell?.environment.daemonVersion ?? "?")
    }

    var body: some View {
        SSection("App") {
            SRow("Version", "Current version of the application.")
                .titleExtra {
                    Button { SettingsShell.copy(version); copied = true } label: {
                        Text(copied ? "Copied" : version).font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(SettingsColors.muted(scheme)).frame(height: 16)
                    }
                    .buttonStyle(.plain)
                    .help("Daemon \(store.shell?.environment.daemonVersion ?? "?") · protocol \(store.shell?.environment.protocolVersion ?? 0). Click to copy.")
                    .accessibilityLabel("Copy version \(version)")
                }
            SRow("Mobile app", "Connect to your server from your phone or tablet.") {
                HStack(spacing: 8) {
                    SButton("iPhone and iPad", systemImage: "iphone") { showPairing = true }
                    SButton("Android", systemImage: "smartphone") {
                        sheetText = ("Android", "There is no Android app yet. Use the pairing link from Sharing & access in a browser on the device.")
                    }
                }
            }
            SRow("Welcome page", "See your agents, import projects, and set up your phone.") {
                SButton("Open") { onOpenWelcome() }
            }
            CliCommandRow()
            AppUpdateSettingsRows()
        }
        SSection("Legal") {
            SRow("Privacy policy", "How Fondation handles your data. Everything stays on your machines; no product usage data is collected.") {
                SButton("View policy") {
                    sheetText = ("Privacy policy", "Fondation runs entirely on your own machines. Threads, settings and files are stored in the local SQLite database of the daemon. Nothing is sent to Fondation servers. Providers (Claude, Codex, ACP agents) receive your prompts under their own terms.")
                }
            }
            SRow("Open source licenses", "Notices for dependencies, assets, and optional tools used by Fondation.") {
                SButton("View licenses") {
                    sheetText = ("Open source licenses", "Rust: tokio, axum, tower-http, serde, rusqlite (SQLite, public domain), tantivy, quinn, rmp-serde, zstd, parking_lot, uuid, thiserror, tracing (MIT / Apache-2.0).\nSwift: SwiftUI, AppKit, AVFoundation (Apple SDK), Sparkle (MIT).\nParts are based on the MIT-licensed T3 Code source (Copyright (c) 2026 T3 Tools Inc.). Fondation is an independent project, not affiliated with or endorsed by T3 Tools Inc.")
                }
            }
        }
        .sheet(isPresented: $showPairing) {
            VStack(spacing: 12) {
                if let pair = store.pairingInfo {
                    QRCodeView(payload: pair.uri).frame(width: 200, height: 200)
                    Text("Scan with Fondation on iPhone or iPad.").font(.system(size: 13))
                } else { ProgressView() }
                SButton("Done") { showPairing = false }
            }
            .padding(24)
            .task { await store.refreshAdminData() }
        }
        .sheet(isPresented: Binding(get: { sheetText != nil }, set: { if !$0 { sheetText = nil } })) {
            VStack(alignment: .leading, spacing: 12) {
                Text(sheetText?.0 ?? "").font(.system(size: 16, weight: .semibold))
                Text(sheetText?.1 ?? "").font(.system(size: 13)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                HStack { Spacer(); SButton("Done") { sheetText = nil } }
            }
            .padding(20)
            .frame(width: 460)
        }
    }
}

// ── Archive ──

/// Copie de `_chat.settings.archived` de T3 : threads archivés groupés par projet (titre de section =
/// projet), "Archived … · Created …", boutons Unarchive / Delete. Les archivés sont ceux que la barre
/// latérale range sous `fondation.sidebar.archived` (lecture seule ici) ; Unarchive passe par
/// `unarchiveNotification`, que la barre latérale applique.
struct ArchiveSettingsPage: View {
    static let archivedKey = "fondation.sidebar.archived"
    static let unarchiveNotification = Notification.Name("fondation.settings.unarchive")

    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    @Binding var scopeProject: String
    @AppStorage(Pref.confirmDelete) private var confirmDelete = true
    @State private var archivedIds: [String] = ArchiveSettingsPage.readArchived()

    /// Clé de la sidebar, lue seulement. `FONDATION_SETTINGS_ARCHIVED=id1,id2` ajoute des ids pour les captures de preuve.
    static func readArchived() -> [String] {
        let extra = (ProcessInfo.processInfo.environment["FONDATION_SETTINGS_ARCHIVED"] ?? "").split(separator: ",").map(String.init)
        return (UserDefaults.standard.stringArray(forKey: archivedKey) ?? []) + extra
    }
    @State private var busy: Set<String> = []
    @State private var toDelete: ThreadSummary?

    private var threads: [ThreadSummary] {
        let ids = Set(archivedIds)
        var seen = Set<String>()
        let all = (store.shell?.activeThreads ?? []) + store.settledThreads
        return all.filter { ids.contains($0.id) && seen.insert($0.id).inserted }
            .filter { scopeProject.isEmpty || $0.projectId == scopeProject }
            .sorted { $0.updatedAtMs > $1.updatedAtMs }
    }

    private var groups: [(project: String, name: String, threads: [ThreadSummary])] {
        var order: [String] = []
        var map: [String: [ThreadSummary]] = [:]
        for t in threads {
            if map[t.projectId] == nil { order.append(t.projectId) }
            map[t.projectId, default: []].append(t)
        }
        return order.map { ($0, projectName($0), map[$0] ?? []) }
    }

    var body: some View {
        SScopeBar(projectId: $scopeProject, projects: store.shell?.projects ?? [], environmentName: "All environments")
        if groups.isEmpty {
            SSection("Archived threads") {
                SRow("No archived threads", "Archived threads will appear here.")
                    .titleIcon("archive")
            }
        }
        ForEach(groups, id: \.project) { g in
            SSection(g.name, icon: AnyView(ProjectBadge(name: g.name).scaleEffect(16.0 / 18.0)), accessory: { EmptyView() }) {
                ForEach(g.threads) { t in row(t) }
            }
        }
        Color.clear.frame(height: 1)
            .confirmationDialog("Delete \(toDelete?.title ?? "")?", isPresented: Binding(get: { toDelete != nil }, set: { if !$0 { toDelete = nil } }), titleVisibility: .visible) {
                Button("Delete", role: .destructive) {
                    if let t = toDelete { delete(t) }
                    toDelete = nil
                }
            } message: { Text("The thread and its chat history are deleted. This cannot be undone.") }
            .task { await store.refreshSettledThreads() }
            .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification).receive(on: RunLoop.main)) { _ in
                let ids = Self.readArchived()
                if ids != archivedIds { archivedIds = ids }
            }
    }

    private func row(_ t: ThreadSummary) -> some View {
        SRow(t.title, "Archived \(T3.relative(t.updatedAtMs)) ago") {
            HStack(spacing: 8) {
                iconButton("archive-x", label: "Unarchive \(t.title)", help: "Unarchive", destructive: false) { unarchive(t) }
                iconButton("trash-2", label: "Delete \(t.title)", help: "Delete", destructive: true) {
                    if confirmDelete { toDelete = t } else { delete(t) }
                }
            }
        }
        .contextMenu {
            Button("Unarchive") { unarchive(t) }
            Button("Delete", role: .destructive) { if confirmDelete { toDelete = t } else { delete(t) } }
        }
    }

    /// Bouton `icon-sm` de T3 : 28 px, bordure, variante destructive-outline pour Delete.
    private func iconButton(_ icon: String, label: String, help: String, destructive: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            LucideIcon(name: icon, size: 14)
                .foregroundStyle(destructive ? T3.hex(0xF87171) : SettingsColors.strong(scheme))
                .frame(width: 28, height: 28)
                .sField()
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(busy.contains(label))
        .help(help)
        .accessibilityLabel(label)
    }

    private func projectName(_ id: String) -> String { store.shell?.projects.first { $0.id == id }?.name ?? "No project" }

    private func unarchive(_ t: ThreadSummary) {
        NotificationCenter.default.post(name: Self.unarchiveNotification, object: [t.id])
        archivedIds.removeAll { $0 == t.id }
    }

    private func delete(_ t: ThreadSummary) {
        Task {
            await store.deleteThread(t.id)
            NotificationCenter.default.post(name: Self.unarchiveNotification, object: [t.id])
            await store.refreshSettledThreads()
        }
    }
}
