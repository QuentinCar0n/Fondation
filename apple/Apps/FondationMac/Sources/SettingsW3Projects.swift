import AppKit
import FondationKit
import SwiftUI

// Réglages > Projects, pendant ProjectWorktreeLayoutSettings et ProjectActionsList :
// commandes `worktreeLayout` du fondation.json à approuver (démon : worktree_layout.rs), badges d'action
// « on settle » / « preview · desktop only », et lancement des actions `runOnSettle` au réglage d'un fil.

/// Requête JSON brute vers le démon (mêmes routes que les apps mobiles), par `DaemonClient` :
/// jeton, délai et, sur échec de transport, statut 0 avec la raison dans `{"error": ...}`.
enum W3HTTP {
    static func send(_ base: URL, _ path: String, method: String = "GET", json: Any? = nil, timeout: TimeInterval = 15) async -> (Int, Data) {
        var req = URLRequest(url: base.appendingPathComponent(path))
        req.httpMethod = method
        req.timeoutInterval = timeout
        if let json, let body = try? JSONSerialization.data(withJSONObject: json) {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
        }
        return await DaemonClient.shared.statusAndData(for: req)
    }

    /// Text for a failed answer: why the server could not be reached (status 0) or its error.
    static func failure(_ code: Int, _ data: Data) -> String {
        DaemonClient.errorText(data) ?? (code == 0 ? "Could not reach the server" : "HTTP \(code)")
    }

    static func object(_ data: Data) -> [String: Any] { (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:] }
}

/// Section « Worktree layout » : n'apparaît que si le fondation.json du projet déclare des commandes.
struct ProjectWorktreeLayoutSection: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    let project: Project

    struct Command: Identifiable { let kind: String; let command: String; let approved: Bool; var id: String { kind } }

    @State private var commands: [Command] = []
    @State private var policyDenial: String?
    @State private var loadError: String?
    @State private var saving: String?
    @State private var cannotApprove = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) { // not a Group: an empty one never runs its .task
            if let loadError, commands.isEmpty {
                SSection("Worktree layout") {
                    SRow("Could not load the worktree layout commands", loadError) {
                        SButton("Retry") { Task { await load() } }
                    }
                }
            } else if !commands.isEmpty {
                SSection("Worktree layout", info: policyDenial == nil ? "This project's fondation.json sets up worktree chats with its own commands. They run on this environment's machine with your permissions, and only as approved here: a command whose text changes needs approval again." : "") {
                    Text(policyDenial ?? "Approved commands run on this environment's machine with your permissions.")
                        .settingsFont(12).foregroundStyle(SettingsColors.muted(scheme))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16).padding(.vertical, 10)
                    ForEach(commands) { c in row(c) }
                    if cannotApprove {
                        Text("This connection cannot approve commands. Use a client that can use the terminal.")
                            .settingsFont(12).foregroundStyle(SettingsColors.muted(scheme))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 16).padding(.vertical, 8)
                    }
                }
            }
        }
        .task(id: project.id) { await load() }
    }

    private func row(_ c: Command) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(c.kind == "create" ? "Create command" : "Remove command").settingsFont(14, .medium).foregroundStyle(SettingsColors.strong(scheme))
                badge(policyDenial != nil ? "Off" : c.approved ? "Approved" : "Needs approval",
                      tint: policyDenial != nil ? SettingsColors.muted(scheme) : c.approved ? FStyle.hex(0x10B981) : FStyle.hex(0xF59E0B))
                Spacer()
                SButton(c.approved ? "Revoke" : "Approve", prominent: !c.approved) { Task { await save(c, approve: !c.approved) } }
                    .disabled(saving != nil || cannotApprove || (!c.approved && policyDenial != nil))
                    .accessibilityLabel(c.approved ? "Revoke approval of the \(c.kind) command" : "Approve the \(c.kind) command")
            }
            Text(c.command).textFont(11.5, design: .monospaced).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10).padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 6).fill(SettingsColors.muted(scheme).opacity(0.08)))
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .pageInfoNote(c.kind == "create" ? "Create command" : "Remove command",
                      c.kind == "create" ? "Runs in the project folder to lay out a new worktree chat's folder." : "Runs to take a worktree chat's folder down again.")
    }

    private func badge(_ text: String, tint: Color) -> some View {
        Text(text).settingsFont(11, .medium).foregroundStyle(tint)
            .padding(.horizontal, 6).frame(height: 18)
            .background(Capsule().fill(tint.opacity(0.12)))
    }

    private func apply(_ data: Data) {
        let obj = W3HTTP.object(data)
        commands = ((obj["commands"] as? [[String: Any]]) ?? []).compactMap { d in
            guard let k = d["kind"] as? String, let c = d["command"] as? String else { return nil }
            return Command(kind: k, command: c, approved: d["approved"] as? Bool ?? false)
        }
        if obj.keys.contains("policy_denial") { policyDenial = obj["policy_denial"] as? String }
    }

    private func load() async {
        let (code, data) = await W3HTTP.send(store.baseURL, "api/projects/\(project.id)/layout-commands")
        if code == 200 { loadError = nil; apply(data) }
        else if code == 404 { commands = [] }
        else { loadError = W3HTTP.failure(code, data) }
    }

    /// Approuver envoie le texte affiché : un fichier modifié entre-temps n'est pas approuvé à l'aveugle (409).
    private func save(_ c: Command, approve: Bool) async {
        saving = c.kind
        defer { saving = nil }
        let (code, data) = await W3HTTP.send(store.baseURL, "api/projects/\(project.id)/layout-commands/approve", method: "POST",
                                             json: ["approvals": [["kind": c.kind, "command": approve ? c.command as Any : NSNull()]]])
        if code == 200 { apply(data); return }
        if code == 403 { cannotApprove = true }
        ToastCenter.shared.show(.error, approve ? "Could not approve the command" : "Could not revoke the approval",
                                description: String(data: data, encoding: .utf8) ?? "")
        await load()
    }
}

/// Badges d'une action importée du fondation.json.
struct ProjectActionBadges: View {
    @Environment(\.colorScheme) private var scheme
    let action: ProjectAction
    var body: some View {
        HStack(spacing: 4) {
            if action.runOnSettle == true { pill("on settle") }
            if let u = action.previewUrl, !u.isEmpty { pill("preview · desktop only").help(u) }
        }
    }
    private func pill(_ t: String) -> some View {
        Text(t).settingsFont(10.5).foregroundStyle(SettingsColors.muted(scheme)).lineLimit(1).fixedSize()
            .padding(.horizontal, 5).frame(height: 16)
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(SettingsColors.muted(scheme).opacity(0.35), lineWidth: 1))
    }
}

/// Actions `runOnSettle` : lancées dans le worktree du fil quand il est réglé (fils sans worktree propre ignorés).
@MainActor
enum ProjectSettleActions {
    static func run(store: FondationStoreViewModel, threadIds: [String]) {
        let threads = (store.shell?.activeThreads ?? []).filter { threadIds.contains($0.id) }
        for t in threads {
            guard let path = t.worktreePath, !path.isEmpty else { continue }
            let key = "project-actions.\(t.projectId)"
            Task {
                var actions = MacKV.cached(store, key, as: [ProjectAction].self) ?? []
                if let r = await MacKV.read(store, key, as: [ProjectAction].self) { actions = r ?? [] }
                let onSettle = actions.filter { $0.runOnSettle == true && !$0.command.isEmpty }
                guard !onSettle.isEmpty else { return }
                let tid = "settle_\(t.id.prefix(12))"
                await store.openTerminal(terminalId: tid, cwd: path)
                for a in onSettle { await store.writeTerminal(terminalId: tid, input: a.command + "\n") }
            }
        }
    }

    /// `previewUrl` : ouverte dans le navigateur de l'app quand l'action se lance.
    static func openPreview(_ a: ProjectAction) {
        guard let s = a.previewUrl, let url = URL(string: s) else { return }
        NotificationCenter.default.post(name: .fondationOpenInPreviewBrowser, object: url)
    }
}
