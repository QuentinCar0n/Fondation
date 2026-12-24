import Foundation
import SwiftUI
#if canImport(AppKit)
import AppKit
#endif

// Sauvegarde des conversations et mémoire des agents (fonction Fondation, absente).
// Le démon fait tout (memory_backup/, routes /api/memory/*) : clone local du dépôt privé, rendu
// Markdown masqué, commit et push à la fin de chaque tour, serveur MCP `fondation-memory`.
// Cette page montre l'état, choisit le dépôt, règle les exclusions et la mémoire. Aucun jeton
// ne passe par l'app : le démon réutilise la connexion GitHub (app Fondation, GH_TOKEN ou gh).

public struct MemoryBackupConfig: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var remoteUrl: String
    public var repoFullName: String?
    public var webUrl: String?
    public var visibilityChecked: Bool
    public var branch: String
    public var intervalMinutes: Int
    public var includeJson: Bool
    public var excludeSensitiveConnectors: Bool
    public var excludedProjects: [String]
    public var excludedThreads: [String]
    public var agentMemory: Bool
    public var injectMemory: Bool
}

public struct MemoryBackupState: Codable, Equatable, Sendable {
    public var lastSyncMs: Int64?
    public var lastPushMs: Int64?
    public var lastAttemptMs: Int64?
    public var lastCommit: String?
    public var lastError: String?
    public var offline: Bool
    public var pendingCommits: Int
    public var threadsInBackup: Int
    public var lastBackupThreads: Int
    public var importedExistingAtMs: Int64?
}

public struct MemoryAccessEntry: Codable, Equatable, Sendable, Identifiable {
    public var atMs: Int64
    public var threadId: String
    public var tool: String
    public var detail: String
    public var results: Int
    public var id: String { "\(atMs)-\(tool)-\(detail)" }
}

public struct MemoryGitHub: Codable, Equatable, Sendable {
    public var signedIn: Bool?
    public var login: String?
}

public struct MemoryBackupStatus: Codable, Equatable, Sendable {
    public var config: MemoryBackupConfig
    public var state: MemoryBackupState
    public var dirtyThreads: Int
    public var repoReady: Bool
    public var localPath: String
    public var defaultRepoName: String
    public var github: MemoryGitHub
    public var accessLog: [MemoryAccessEntry]
    public var syncError: String?
    /// Why the encrypted copy of the memories cannot be read or written.
    public var memoriesProblem: String?
}

public struct MemoryRepo: Codable, Equatable, Sendable, Identifiable {
    public var fullName: String
    public var `private`: Bool
    public var webUrl: String?
    public var id: String { fullName }
}

@MainActor
@Observable
public final class ConversationMemoryModel {
    public var status: MemoryBackupStatus?
    public var repos: [MemoryRepo] = []
    public var reposLoaded = false
    public var busy: String?
    public var error: String?
    public var memoryText = ""
    public var memoryPath = ""
    public var memoryProjectId = ""
    public var memorySaved = false
    @ObservationIgnored private var baseURL: URL?

    public init() {}

    /// Exclusions des fils, partagées avec les menus des fils (« Exclude from backup »).
    public static let shared = ConversationMemoryModel()

    public func load(_ base: URL) async {
        baseURL = base
        if let s: MemoryBackupStatus = await request("api/memory") { status = s }
    }

    public func refresh() async {
        guard let base = baseURL else { return }
        await load(base)
    }

    public func loadRepos() async {
        guard let obj: [String: AnyCodableValue] = await request("api/memory/repos"),
              case .array(let list)? = obj["repos"] else { reposLoaded = true; return }
        repos = list.compactMap { v in
            guard case .object(let o) = v, case .string(let n)? = o["fullName"] else { return nil }
            var priv = false
            if case .bool(let p)? = o["private"] { priv = p }
            var web: String?
            if case .string(let w)? = o["webUrl"] { web = w }
            return MemoryRepo(fullName: n, private: priv, webUrl: web)
        }
        reposLoaded = true
    }

    public func connect(repo: String) async { await act("Connecting…", "api/memory/connect", body: ["repo": repo]) }
    public func connect(remoteURL: String) async { await act("Connecting…", "api/memory/connect", body: ["remoteUrl": remoteURL]) }
    public func createRepository(name: String) async { await act("Creating…", "api/memory/create-repo", body: ["name": name]) }
    public func backUpNow() async { await act("Backing up…", "api/memory/backup-now", body: [:]) }
    public func backUpExisting() async { await act("Backing up all conversations…", "api/memory/import-existing", body: [:]) }
    public func disconnect() async { await act("Disconnecting…", "api/memory/disconnect", body: [:]) }

    public func update(_ patch: [String: Any]) async {
        if let s: MemoryBackupStatus = await request("api/memory/config", method: "PUT", body: patch) { status = s }
    }

    public func isThreadExcluded(_ id: String) -> Bool { status?.config.excludedThreads.contains(id) ?? false }

    public func setThreadExcluded(_ id: String, _ excluded: Bool) async {
        let _: [String: AnyCodableValue]? = await request("api/memory/threads/\(id)/exclude", method: "POST", body: ["excluded": excluded])
        await refresh()
    }

    public func loadMemory(projectId: String) async {
        memoryProjectId = projectId
        memorySaved = false
        guard let obj: [String: AnyCodableValue] = await request("api/memory/projects/\(projectId)/memory") else { memoryText = ""; return }
        if case .string(let t)? = obj["text"] { memoryText = t }
        if case .string(let p)? = obj["path"] { memoryPath = p }
    }

    public func saveMemory() async {
        guard !memoryProjectId.isEmpty else { return }
        let r: [String: AnyCodableValue]? = await request("api/memory/projects/\(memoryProjectId)/memory", method: "PUT", body: ["text": memoryText])
        if let r, case .string(let t)? = r["text"] { memoryText = t; memorySaved = true }
    }

    public func clearAccessLog() async {
        let _: [String: AnyCodableValue]? = await request("api/memory/access-log", method: "DELETE")
        await refresh()
    }

    private func act(_ label: String, _ path: String, body: [String: Any]) async {
        busy = label
        error = nil
        defer { busy = nil }
        guard let base = baseURL else { return }
        var req = URLRequest(url: base.appendingPathComponent(path), timeoutInterval: 300)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (d, r) = try? await DaemonClient.shared.data(for: req) else {
            error = "The server could not be reached."
            return
        }
        if (r as? HTTPURLResponse)?.statusCode == 200, let s = try? JSONDecoder().decode(MemoryBackupStatus.self, from: d) {
            status = s
            error = s.syncError
        } else {
            error = (try? JSONSerialization.jsonObject(with: d) as? [String: Any])?["error"] as? String ?? "The request failed."
            await refresh()
        }
    }

    private func request<T: Decodable>(_ path: String, method: String = "GET", body: [String: Any]? = nil) async -> T? {
        guard let base = baseURL else { return nil }
        var req = URLRequest(url: base.appendingPathComponent(path), timeoutInterval: 90)
        req.httpMethod = method
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        guard let (d, r) = try? await DaemonClient.shared.data(for: req), (r as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(T.self, from: d)
    }

    // MARK: Libellés

    /// « Backed up 3 min ago », « 2 commits waiting », « Not set up ».
    public var statusLine: String {
        guard let s = status else { return "Loading…" }
        guard s.config.enabled else { return "Not set up" }
        if let busy { return busy }
        if s.state.offline { return "\(s.state.pendingCommits) commit\(s.state.pendingCommits == 1 ? "" : "s") waiting for the network" }
        if s.state.lastError != nil { return "Last backup failed" }
        if let p = s.state.lastPushMs ?? s.state.lastSyncMs { return "Backed up \(Self.relative(p))" }
        return "Waiting for the first backup"
    }

    public var statusTone: StatusTone {
        guard let s = status, s.config.enabled else { return .idle }
        if s.state.offline { return .pending }
        if s.state.lastError != nil { return .error }
        return s.state.lastPushMs == nil ? .pending : .ok
    }

    public enum StatusTone { case ok, pending, error, idle }

    public static func relative(_ ms: Int64) -> String {
        let d = Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
        let secs = Int(Date().timeIntervalSince(d))
        if secs < 45 { return "just now" }
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .short
        return f.localizedString(for: d, relativeTo: Date())
    }
}

/// Valeur JSON générique (réponses sans modèle dédié).
public enum AnyCodableValue: Codable, Equatable, Sendable {
    case string(String), bool(Bool), number(Double), array([AnyCodableValue]), object([String: AnyCodableValue]), null

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([AnyCodableValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: AnyCodableValue].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let s): try c.encode(s)
        case .bool(let b): try c.encode(b)
        case .number(let n): try c.encode(n)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        case .null: try c.encodeNil()
        }
    }
}

// MARK: - Vue partagée (Mac et iOS)

/// Page « Memory » : état de la sauvegarde, dépôt connecté, « Back up now », « Open repository »,
/// exclusions, options de mémoire, MEMORY.md du projet et journal des accès. Surfaces Liquid Glass,
/// couleurs des 3 thèmes via.*.
public struct ConversationMemorySettingsView: View {
    @Bindable var model: ConversationMemoryModel
    let baseURL: URL
    let projects: [Project]
    let compact: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.openURL) private var openURL
    @State private var newRepoName = "fondation-memory"
    @State private var otherRemote = ""
    @State private var showOther = false
    @State private var confirmDisconnect = false
    @State private var showAllLog = false
    /// Where the page has an info button, explanations go behind it.
    @Environment(\.pageInfoHosted) private var infoHosted

    public init(model: ConversationMemoryModel, baseURL: URL, projects: [Project], compact: Bool = false) {
        self.model = model
        self.baseURL = baseURL
        self.projects = projects
        self.compact = compact
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: compact ? 22 : 16, style: .continuous) }

    public var body: some View {
        VStack(alignment: .leading, spacing: compact ? 18 : 16) {
            if let s = model.status {
                statusCard(s)
                if s.config.enabled {
                    syncCard(s)
                    privacyCard(s)
                    memoryCard(s)
                    logCard(s)
                } else {
                    connectCard(s)
                    // Agents read memories with or without a backup.
                    if !s.accessLog.isEmpty { logCard(s) }
                }
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, alignment: .center).padding(30)
            }
        }
        .task { await model.load(baseURL) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("memory-settings")
    }

    // MARK: Cartes

    /// `footer` stays on the page. `info` explains: behind the info button, or under the card without one.
    private func card<C: View>(_ title: String?, footer: String? = nil, info: String? = nil, @ViewBuilder _ content: () -> C) -> some View {
        let under = [footer, infoHosted ? nil : info].compactMap { $0 }.joined(separator: " ")
        return VStack(alignment: .leading, spacing: 8) {
            if let title {
                Text(title).textFont(compact ? 13 : 12, weight: .medium).foregroundStyle(FStyle.textMuted(scheme))
                    .padding(.horizontal, 4)
            }
            VStack(alignment: .leading, spacing: 0) { content() }
                .frame(maxWidth: .infinity, alignment: .leading)
                .policySurface(shape, fallback: FStyle.cardBg(scheme), border: FStyle.cardBorder(scheme))
            if !under.isEmpty {
                Text(under).textFont(12).foregroundStyle(FStyle.textMuted(scheme))
                    .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 4)
            }
        }
        .pageInfoSection(title ?? "", infoHosted ? info : nil)
    }

    private func row<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        HStack(spacing: 10) { content() }
            .padding(.horizontal, 14).padding(.vertical, compact ? 12 : 10)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var divider: some View { Rectangle().fill(FStyle.cardBorder(scheme).opacity(0.6)).frame(height: 0.5).padding(.leading, 14) }

    private func toneColor(_ t: ConversationMemoryModel.StatusTone) -> Color {
        switch t {
        case .ok: .green
        case .pending: .orange
        case .error: .red
        case .idle: FStyle.textMuted(scheme)
        }
    }

    private static let about = "Every chat, as Markdown, in a private git repository your agents can search."

    private func statusCard(_ s: MemoryBackupStatus) -> some View {
        card(nil) {
            row {
                Image(systemName: "externaldrive.badge.icloud").glyphFont(17, weight: .medium).foregroundStyle(FStyle.fg(scheme))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Conversation backup").textFont(15, weight: .semibold).foregroundStyle(FStyle.textStrong(scheme))
                    // Says where the conversations go. Once a repository is connected, the rows below name it.
                    if !s.config.enabled || !infoHosted {
                        Text(Self.about)
                            .textFont(12).foregroundStyle(FStyle.textMuted(scheme)).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
            }
            divider
            row {
                Circle().fill(toneColor(model.statusTone)).frame(width: 7, height: 7)
                Text(model.statusLine).textFont(13, weight: .medium).foregroundStyle(FStyle.text(scheme))
                    .accessibilityIdentifier("memory-status-line")
                Spacer(minLength: 8)
                if model.busy != nil { ProgressView().controlSize(.small) }
            }
            if s.config.enabled {
                divider
                row {
                    Text("Repository").textFont(13).foregroundStyle(FStyle.textMuted(scheme))
                    Spacer(minLength: 8)
                    Text(s.config.repoFullName ?? s.config.remoteUrl).textFont(13, design: .monospaced)
                        .foregroundStyle(FStyle.text(scheme)).lineLimit(1).truncationMode(.middle)
                        .accessibilityIdentifier("memory-repo")
                }
                if !s.config.visibilityChecked {
                    divider
                    row {
                        Label("Fondation cannot check that this remote is private. Make sure it is.", systemImage: "exclamationmark.triangle")
                            .textFont(12).foregroundStyle(.orange)
                    }
                }
                divider
                row {
                    Text("Chats in backup").textFont(13).foregroundStyle(FStyle.textMuted(scheme))
                    Spacer()
                    Text("\(s.state.threadsInBackup)").textFont(FStyle.status(13)).foregroundStyle(FStyle.text(scheme))
                }
                if s.state.pendingCommits > 0 || s.dirtyThreads > 0 {
                    divider
                    row {
                        Text("Waiting").textFont(13).foregroundStyle(FStyle.textMuted(scheme))
                        Spacer()
                        Text("\(s.dirtyThreads) chat\(s.dirtyThreads == 1 ? "" : "s"), \(s.state.pendingCommits) commit\(s.state.pendingCommits == 1 ? "" : "s")")
                            .textFont(FStyle.status(13)).foregroundStyle(FStyle.text(scheme))
                    }
                }
                if let e = model.error ?? s.state.lastError, !s.state.offline {
                    divider
                    row { Text(e).textFont(12).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
                }
                if let e = s.memoriesProblem {
                    divider
                    row { Text(e).textFont(12).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
                        .accessibilityIdentifier("memories-backup-problem")
                }
                divider
                buttonsRow(s)
            }
        }
    }

    private func buttonsRow(_ s: MemoryBackupStatus) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { buttons(s) }
            VStack(alignment: .leading, spacing: 8) { buttons(s) }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .confirmationDialog("Disconnect the backup repository?", isPresented: $confirmDisconnect, titleVisibility: .visible) {
            Button("Disconnect", role: .destructive) { Task { await model.disconnect() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Backups stop and the local copy is removed. The repository and its history stay on the remote.")
        }
    }

    @ViewBuilder private func buttons(_ s: MemoryBackupStatus) -> some View {
        pill("Back up now", icon: "arrow.triangle.2.circlepath", prominent: true) { Task { await model.backUpNow() } }
            .disabled(model.busy != nil)
            .accessibilityIdentifier("memory-backup-now")
        pill("Open repository", icon: "arrow.up.right.square") { openRepository(s) }
            .accessibilityIdentifier("memory-open-repo")
        if s.state.importedExistingAtMs == nil {
            pill("Back up existing conversations", icon: "tray.full") { Task { await model.backUpExisting() } }
                .disabled(model.busy != nil)
        }
        Spacer(minLength: 0)
        pill("Disconnect", icon: "xmark", destructive: true) { confirmDisconnect = true }
    }

    private func openRepository(_ s: MemoryBackupStatus) {
        if let w = s.config.webUrl, let u = URL(string: w) {
            openURL(u)
            return
        }
        #if os(macOS)
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: s.localPath)])
        #endif
    }

    // MARK: Connexion

    private func connectCard(_ s: MemoryBackupStatus) -> some View {
        VStack(alignment: .leading, spacing: compact ? 18 : 16) {
            card("GitHub", info: "Fondation creates and pushes to a private repository only. Public repositories are refused.") {
                row {
                    Image(systemName: s.github.signedIn == true ? "checkmark.circle.fill" : "person.crop.circle.badge.questionmark")
                        .foregroundStyle(s.github.signedIn == true ? .green : FStyle.textMuted(scheme))
                    Text(s.github.signedIn == true ? "Signed in as \(s.github.login ?? "GitHub")" : "Uses your GitHub sign-in (Source control), GH_TOKEN or the gh login.")
                        .textFont(13).foregroundStyle(FStyle.text(scheme)).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                divider
                let create = pill("Create private repository", icon: "lock.fill", prominent: true) {
                    Task { await model.createRepository(name: newRepoName.isEmpty ? s.defaultRepoName : newRepoName) }
                }
                .disabled(model.busy != nil)
                .accessibilityIdentifier("memory-create-repo")
                if compact {
                    VStack(alignment: .leading, spacing: 10) {
                        field("Repository name", $newRepoName, prompt: s.defaultRepoName)
                        create
                    }
                    .padding(.horizontal, 14).padding(.vertical, 12)
                } else {
                    row {
                        field("Repository name", $newRepoName, prompt: s.defaultRepoName)
                        create
                    }
                }
                divider
                repoList
                if let e = model.error {
                    divider
                    row { Text(e).textFont(12).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
                        .accessibilityIdentifier("memory-error")
                }
                if let b = model.busy {
                    divider
                    row { ProgressView().controlSize(.small); Text(b).textFont(12).foregroundStyle(FStyle.textMuted(scheme)) }
                }
            }
            card("Any git remote", info: "SSH or HTTPS, on any host. The daemon pushes with this machine's git credentials.") {
                row {
                    field("Remote", $otherRemote, prompt: "git@host:you/memory.git")
                    pill("Connect", icon: "link") { Task { await model.connect(remoteURL: otherRemote) } }
                        .disabled(otherRemote.trimmingCharacters(in: .whitespaces).isEmpty || model.busy != nil)
                }
            }
        }
        .task { if !model.reposLoaded { await model.loadRepos() } }
    }

    @ViewBuilder private var repoList: some View {
        if !model.reposLoaded {
            row { ProgressView().controlSize(.small); Text("Loading your repositories…").textFont(12).foregroundStyle(FStyle.textMuted(scheme)) }
        } else if model.repos.isEmpty {
            row { Text("No repository listed. Create one above, or connect any git remote below.").textFont(12).foregroundStyle(FStyle.textMuted(scheme)) }
        } else {
            VStack(alignment: .leading, spacing: 0) {
                Text("Or use an existing repository").textFont(11, weight: .medium).foregroundStyle(FStyle.textMuted(scheme))
                    .padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 4)
                ForEach(model.repos.prefix(12)) { r in
                    Button {
                        if r.private { Task { await model.connect(repo: r.fullName) } }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: r.private ? "lock" : "globe").glyphFont(11).foregroundStyle(FStyle.textMuted(scheme)).frame(width: 14)
                            Text(r.fullName).textFont(13, design: .monospaced).foregroundStyle(r.private ? FStyle.text(scheme) : FStyle.textMuted(scheme))
                            Spacer(minLength: 6)
                            Text(r.private ? "Use" : "Public, not allowed").textFont(11, weight: .medium)
                                .foregroundStyle(r.private ? FStyle.accent(scheme) : FStyle.textMuted(scheme))
                        }
                        .padding(.horizontal, 14).padding(.vertical, 7)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!r.private || model.busy != nil)
                }
            }
            .padding(.bottom, 6)
        }
    }

    // MARK: Réglages

    private func binding(_ get: @escaping (MemoryBackupConfig) -> Bool, _ key: String) -> Binding<Bool> {
        Binding(get: { model.status.map { get($0.config) } ?? false },
                set: { v in Task { await model.update([key: v]) } })
    }

    private func toggleRow(_ title: String, _ detail: String?, _ b: Binding<Bool>, id: String) -> some View {
        row {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).textFont(13, weight: .medium).foregroundStyle(FStyle.text(scheme))
                if let detail, !infoHosted { Text(detail).textFont(12).foregroundStyle(FStyle.textMuted(scheme)).fixedSize(horizontal: false, vertical: true) }
            }
            Spacer(minLength: 8)
            memorySwitch(b).accessibilityIdentifier(id)
        }
        .pageInfoNote(title, infoHosted ? detail : nil)
    }

    private func syncCard(_ s: MemoryBackupStatus) -> some View {
        card("Sync", info: "Fondation commits at the end of each turn, and at most every \(s.config.intervalMinutes) min while a turn runs. Offline, commits wait and go out when the remote is back.") {
            row {
                Text("Back up running turns every").textFont(13, weight: .medium).foregroundStyle(FStyle.text(scheme))
                Spacer(minLength: 8)
                if Self.offscreen {
                    Text("\(s.config.intervalMinutes) min  −  +").textFont(FStyle.status(13)).foregroundStyle(FStyle.text(scheme))
                } else {
                    Stepper("\(s.config.intervalMinutes) min", value: Binding(
                        get: { model.status?.config.intervalMinutes ?? 5 },
                        set: { v in Task { await model.update(["intervalMinutes": v]) } }), in: 1...120)
                        .textFont(FStyle.status(13)).fixedSize()
                }
            }
            divider
            toggleRow("Full JSON export", "One .json per chat next to its Markdown, for a future re-import.", binding({ $0.includeJson }, "includeJson"), id: "memory-include-json")
        }
    }

    private func privacyCard(_ s: MemoryBackupStatus) -> some View {
        card("Privacy", footer: "Secrets are masked before anything is written.",
             info: "Secrets: API keys, tokens, passwords, Authorization headers, private keys and values from secret tools. Attachments and tool output are never backed up.") {
            toggleRow("Leave out Health and Finances", "Results of these connectors never reach the repository.", binding({ $0.excludeSensitiveConnectors }, "excludeSensitiveConnectors"), id: "memory-exclude-sensitive")
            if !projects.isEmpty {
                divider
                Text("Projects").textFont(11, weight: .medium).foregroundStyle(FStyle.textMuted(scheme))
                    .padding(.horizontal, 14).padding(.top, 10)
                ForEach(projects) { p in
                    row {
                        Text(p.name).textFont(13).foregroundStyle(FStyle.text(scheme)).lineLimit(1)
                        Spacer(minLength: 8)
                        memorySwitch(Binding(
                            get: { !(model.status?.config.excludedProjects.contains(p.id) ?? false) },
                            set: { on in
                                var list = model.status?.config.excludedProjects ?? []
                                list.removeAll { $0 == p.id }
                                if !on { list.append(p.id) }
                                Task { await model.update(["excludedProjects": list]) }
                            }))
                            .accessibilityLabel("Back up \(p.name)")
                    }
                }
            }
            if !s.config.excludedThreads.isEmpty {
                divider
                row {
                    Text("\(s.config.excludedThreads.count) chat\(s.config.excludedThreads.count == 1 ? "" : "s") excluded").textFont(13).foregroundStyle(FStyle.text(scheme))
                    Spacer()
                    pill("Include all", icon: "arrow.uturn.backward") { Task { await model.update(["excludedThreads": [String]()]) } }
                }
            }
        }
    }

    private func memoryCard(_ s: MemoryBackupStatus) -> some View {
        card("Memory", info: "Agents get the fondation-memory tools (search, get, recent, note). MEMORY.md holds the durable facts of a project; with “Use memory in new chats”, it is given to the agent at the start of each turn.") {
            toggleRow("Memory for agents", "Claude, Codex and ACP agents can search past conversations.", binding({ $0.agentMemory }, "agentMemory"), id: "memory-agent-toggle")
            divider
            toggleRow("Use memory in new chats", "Adds the project's MEMORY.md as a short note to each turn. Off by default.", binding({ $0.injectMemory }, "injectMemory"), id: "memory-inject-toggle")
            if !projects.isEmpty {
                divider
                row {
                    Text("MEMORY.md").textFont(13, weight: .medium).foregroundStyle(FStyle.text(scheme))
                    Spacer(minLength: 8)
                    Picker("Project", selection: Binding(
                        get: { model.memoryProjectId.isEmpty ? (projects.first?.id ?? "") : model.memoryProjectId },
                        set: { id in Task { await model.loadMemory(projectId: id) } })) {
                        ForEach(projects) { Text($0.name).tag($0.id) }.controlText()
                    }
                    .labelsHidden().pickerStyle(.menu).fixedSize()
                }
                memoryEditor
                    .textFont(12.5, design: .monospaced)
                    .padding(8)
                    .frame(minHeight: compact ? 140 : 120, maxHeight: 260)
                    .background(FStyle.codeBg(scheme), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .padding(.horizontal, 14)
                    .accessibilityIdentifier("memory-md-editor")
                row {
                    Text(model.memorySaved ? "Saved. Pushed with the next backup." : (model.memoryPath.isEmpty ? " " : model.memoryPath))
                        .textFont(11, design: model.memorySaved ? .default : .monospaced).foregroundStyle(FStyle.textMuted(scheme))
                    Spacer()
                    pill("Save", icon: "checkmark", prominent: true) { Task { await model.saveMemory() } }
                }
            }
        }
        .task {
            if model.memoryProjectId.isEmpty, let p = projects.first { await model.loadMemory(projectId: p.id) }
        }
    }

    private func logCard(_ s: MemoryBackupStatus) -> some View {
        card("What agents read", info: "Every memory search, read, note and MEMORY.md injection is listed here.") {
            if s.accessLog.isEmpty {
                row { Text("No memory access yet").textFont(13).foregroundStyle(FStyle.textMuted(scheme)) }
            } else {
                ForEach(Array(s.accessLog.prefix(showAllLog ? 50 : 6).enumerated()), id: \.element.id) { i, e in
                    if i > 0 { divider }
                    row {
                        Image(systemName: icon(e.tool)).glyphFont(12).foregroundStyle(FStyle.textMuted(scheme)).frame(width: 16)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(e.detail).textFont(12.5).foregroundStyle(FStyle.text(scheme)).lineLimit(2)
                            Text("\(e.tool) · \(e.results) result\(e.results == 1 ? "" : "s") · \(ConversationMemoryModel.relative(e.atMs))")
                                .textFont(FStyle.status(11)).foregroundStyle(FStyle.textMuted(scheme))
                        }
                        Spacer(minLength: 0)
                    }
                }
                divider
                row {
                    if s.accessLog.count > 6 {
                        Button(showAllLog ? "Show fewer" : "Show all \(s.accessLog.count)") { showAllLog.toggle() }
                            .buttonStyle(.plain).textFont(12, weight: .medium).foregroundStyle(FStyle.accent(scheme))
                    }
                    Spacer()
                    Button("Clear") { Task { await model.clearAccessLog() } }
                        .buttonStyle(.plain).textFont(12, weight: .medium).foregroundStyle(FStyle.textMuted(scheme))
                }
            }
        }
    }

    /// Captures hors écran (ImageRenderer ne dessine pas les contrôles AppKit) : contrôles dessinés.
    /// Debug builds only: a Release build always draws the real controls.
    static var offscreen: Bool {
        #if DEBUG
        drawnForTest || ProcessInfo.processInfo.environment["FONDATION_RENDER_DIR"] != nil
        #else
        false
        #endif
    }
    /// A test that compares pictures needs the drawn controls without a render folder.
    @TaskLocal static var drawnForTest = false

    @ViewBuilder private func memorySwitch(_ b: Binding<Bool>) -> some View {
        if Self.offscreen {
            Capsule().fill(b.wrappedValue ? Color.green : FStyle.pill(scheme))
                .frame(width: 38, height: 22)
                .overlay(alignment: b.wrappedValue ? .trailing : .leading) { Circle().fill(.white).padding(2) }
        } else {
            Toggle("", isOn: b).labelsHidden().toggleStyle(.switch)
        }
    }

    @ViewBuilder private func field(_ label: String, _ text: Binding<String>, prompt: String) -> some View {
        Group {
            if Self.offscreen {
                Text(text.wrappedValue.isEmpty ? prompt : text.wrappedValue)
                    .foregroundStyle(text.wrappedValue.isEmpty ? FStyle.textMuted(scheme) : FStyle.text(scheme))
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                TextField(label, text: text, prompt: Text(prompt))
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
            }
        }
        .textFont(13, design: .monospaced)
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(FStyle.codeBg(scheme), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    @ViewBuilder private var memoryEditor: some View {
        if Self.offscreen {
            Text(model.memoryText).foregroundStyle(FStyle.text(scheme)).frame(maxWidth: .infinity, minHeight: 80, alignment: .topLeading)
        } else {
            TextEditor(text: $model.memoryText).scrollContentBackground(.hidden)
        }
    }

    private func icon(_ tool: String) -> String {
        switch tool {
        case "memory_search": "magnifyingglass"
        case "memory_get": "doc.text"
        case "memory_recent": "clock"
        case "memory_note": "square.and.pencil"
        default: "text.append"
        }
    }

    private func pill(_ title: String, icon: String, prominent: Bool = false, destructive: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .textFont(12, weight: .semibold)
                .labelStyle(.titleAndIcon)
                .lineLimit(1)
                .padding(.horizontal, 11).padding(.vertical, 6)
                .foregroundStyle(destructive ? Color.red : (prominent ? FStyle.canvas(scheme) : FStyle.fg(scheme)))
                .background(prominent ? FStyle.fg(scheme) : FStyle.pill(scheme), in: Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
    }
}
