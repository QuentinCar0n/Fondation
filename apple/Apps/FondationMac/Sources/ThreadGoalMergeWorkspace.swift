import SwiftUI
import FondationKit

// Trois fonctions desktop absentes du Mac :
// - Bannière d'objectif (statut "goal:<thread>") : icône target, « <titre> · <usage> », objectif en dessous et en
//   infobulle (« Goal objective »), actions « Resume » et « Clear » ; échecs « Failed to resume goal. » /
//   « Failed to clear goal. ». Démon : GET / POST /api/threads/{id}/goal (thread_goals.rs).
// - Bouton d'en-tête d'un fork : « Merge back to <parent> » (infobulle « Merge this conversation back into
//   <parent> », ou « Complete a run in this fork before merging it back » quand rien n'est prêt). Démon :
//   GET / POST /api/threads/{id}/merge-back (thread_merge_back.rs), transfert de contexte, aucune action git.
// - Carte « Workspace folder missing » : chemin, « Change project folder » (dossier du projet) ou « Choose folder »
//   (worktree), « Continue without project », « Check again » / « Checking… ». Le choix du dossier passe par le
//   navigateur distant GET /api/sources/browse puis POST /api/threads/{id}/workspace-folder (workspace_folder.rs).

// MARK: - Objectif

private struct MacGoal: Decodable, Equatable { let objective: String; let status: String }

private struct MacGoalView: Decodable, Equatable {
    let goal: MacGoal?
    let title: String?
    let usage: String?
    let can_clear: Bool
    let can_resume: Bool
}

@MainActor
@Observable
final class MacThreadGoalStore {
    static let shared = MacThreadGoalStore()
    fileprivate var views: [String: MacGoalView] = [:]
    var pending: Set<String> = []

    func refresh(_ store: FondationStoreViewModel, threadId: String) async {
        let url = store.baseURL.appendingPathComponent("api/threads/\(threadId)/goal")
        guard let (data, resp) = try? await DaemonClient.shared.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let v = try? JSONDecoder().decode(MacGoalView.self, from: data) else { return }
        if views[threadId] != v { views[threadId] = v }
    }

    func run(_ store: FondationStoreViewModel, threadId: String, command: String) async {
        guard !pending.contains(threadId) else { return }
        pending.insert(threadId)
        defer { pending.remove(threadId) }
        var req = URLRequest(url: store.baseURL.appendingPathComponent("api/threads/\(threadId)/goal"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["command": command])
        let r = try? await DaemonClient.shared.data(for: req)
        if ((r?.1 as? HTTPURLResponse)?.statusCode ?? 0) == 200, let d = r?.0, let v = try? JSONDecoder().decode(MacGoalView.self, from: d) {
            views[threadId] = v
            await store.refreshShell()
        } else {
            ToastCenter.shared.show(.error, command == "resume" ? "Failed to resume goal." : "Failed to clear goal.",
                                    description: r.flatMap { String(data: $0.0, encoding: .utf8) })
        }
    }
}

struct MacThreadGoalBanner: View {
    let store: FondationStoreViewModel
    let thread: ThreadSummary
    @State private var goals = MacThreadGoalStore.shared

    var body: some View {
        VStack(spacing: 0) {
            if let v = goals.views[thread.id], let goal = v.goal, let title = v.title {
                ShellBanner(tone: .neutral, icon: "target", title: v.usage.map { "\(title) · \($0)" } ?? title,
                            detail: goal.objective, actions: actions(v), help: "Goal objective: \(goal.objective)")
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Goal objective")
            }
        }
        .task(id: "\(thread.id)|\(thread.runState.isWorking)") {
            while !Task.isCancelled {
                await goals.refresh(store, threadId: thread.id)
                try? await Task.sleep(for: .seconds(4))
            }
        }
    }

    private func actions(_ v: MacGoalView) -> [(String, () -> Void)] {
        let busy = goals.pending.contains(thread.id)
        let (s, tid, g) = (store, thread.id, goals)
        var out: [(String, () -> Void)] = []
        if v.can_resume { out.append(("Resume", { if !busy { Task { await g.run(s, threadId: tid, command: "resume") } } })) }
        if v.can_clear { out.append(("Clear", { if !busy { Task { await g.run(s, threadId: tid, command: "clear") } } })) }
        return out
    }
}

// MARK: - Merge back

private struct MacMergeBackInfo: Decodable, Equatable {
    let available: Bool
    let target_thread_id: String?
    let target_title: String?
    let run_id: String?
}

struct MacMergeBackButton: View {
    @Environment(\.colorScheme) private var scheme
    let store: FondationStoreViewModel
    let thread: ThreadSummary
    let onOpenSource: (ThreadSummary) -> Void
    @State private var info: MacMergeBackInfo?
    @State private var confirm = false
    @State private var merging = false

    private var parentTitle: String? {
        guard let pid = thread.parentThreadId else { return nil }
        return store.shell?.activeThreads.first(where: { $0.id == pid })?.title ?? info?.target_title
    }

    var body: some View {
        let ready = info?.available == true && !merging
        Button { confirm = true } label: {
            Group {
                if merging { ProgressView().controlSize(.mini) } else {
                    Image(systemName: "arrow.triangle.merge").font(.system(size: 12, weight: .medium))
                }
            }
            .foregroundStyle(ready ? FStyle.fg(scheme) : FStyle.fgMuted(scheme))
            .frame(width: 24, height: 24).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!ready)
        .help(info?.available == true
              ? (parentTitle.map { "Merge this conversation back into \($0)" } ?? "Merge this conversation back into its source")
              : "Complete a run in this fork before merging it back")
        .accessibilityLabel(parentTitle.map { "Merge back to \($0)" } ?? "Merge back to source conversation")
        .task(id: "\(thread.id)|\(thread.runState.isWorking)|\(thread.lastSeq)") { await refresh() }
        .confirmationDialog(parentTitle.map { "Merge back to \($0)?" } ?? "Merge back to source?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Merge back") { Task { await merge() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Its latest turn goes to the source thread with its next message. Files and branches stay as they are.")
        }
    }

    private func refresh() async {
        let url = store.baseURL.appendingPathComponent("api/threads/\(thread.id)/merge-back")
        guard let (d, r) = try? await DaemonClient.shared.data(from: url), (r as? HTTPURLResponse)?.statusCode == 200,
              let i = try? JSONDecoder().decode(MacMergeBackInfo.self, from: d) else { return }
        info = i
    }

    private func merge() async {
        guard let i = info, i.available, let target = i.target_thread_id else { return }
        merging = true
        defer { merging = false }
        var req = URLRequest(url: store.baseURL.appendingPathComponent("api/threads/\(thread.id)/merge-back"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["run_id": i.run_id ?? ""])
        let r = try? await DaemonClient.shared.data(for: req)
        guard ((r?.1 as? HTTPURLResponse)?.statusCode ?? 0) == 200 else {
            ToastCenter.shared.show(.error, "Couldn't merge back", description: r.flatMap { String(data: $0.0, encoding: .utf8) })
            return
        }
        await store.refreshShell()
        await refresh()
        if let source = store.shell?.activeThreads.first(where: { $0.id == target }) { onOpenSource(source) }
    }
}

// MARK: - Dossier de travail manquant

private struct MacWorkspaceInfo: Decodable, Equatable { let path: String; let exists: Bool; let change_project: Bool }

private struct MacBrowseListing: Decodable, Equatable {
    struct Entry: Decodable, Equatable, Identifiable { let name: String; let path: String; var id: String { path } }
    let path: String
    let parent: String?
    let exists: Bool
    let entries: [Entry]
    let truncated: Bool?
}

struct MacMissingWorkspaceCard: View {
    @Environment(\.colorScheme) private var scheme
    let store: FondationStoreViewModel
    let thread: ThreadSummary
    @State private var info: MacWorkspaceInfo?
    @State private var checking = false
    @State private var choosing = false

    var body: some View {
        VStack(spacing: 0) {
            if let w = info, !w.exists {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Workspace folder missing").font(.system(size: 13, weight: .medium)).foregroundStyle(FondationPalette.amber)
                        .accessibilityAddTraits(.isHeader)
                    Text(w.path).font(.system(size: 11, design: .monospaced)).foregroundStyle(FondationPalette.amber).textSelection(.enabled)
                    HStack(spacing: 8) {
                        if thread.linkOrigin != "subagent" {
                            Button(w.change_project ? "Change project folder" : "Choose folder") { choosing = true }
                            Button("Continue without project") { Task { await continueWithoutProject() } }
                        }
                        Button(checking ? "Checking…" : "Check again") { Task { await check() } }
                            .buttonStyle(.borderless).disabled(checking)
                    }
                    .controlSize(.small)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(FondationPalette.amber.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(FondationPalette.amber.opacity(0.3)))
                .accessibilityElement(children: .contain)
                .sheet(isPresented: $choosing) {
                    MacWorkspaceFolderSheet(store: store, threadId: thread.id, changeProject: w.change_project) {
                        Task { await check() }
                    }
                }
            }
        }
        .task(id: "\(thread.id)|\(thread.projectId)|\(thread.worktreePath ?? "")") { await check() }
    }

    private func check() async {
        checking = true
        defer { checking = false }
        let url = store.baseURL.appendingPathComponent("api/threads/\(thread.id)/workspace")
        guard let (d, r) = try? await DaemonClient.shared.data(from: url), (r as? HTTPURLResponse)?.statusCode == 200,
              let i = try? JSONDecoder().decode(MacWorkspaceInfo.self, from: d) else { return }
        info = i
    }

    private func continueWithoutProject() async {
        guard let pid = await store.ensureNoProject() else { return }
        var req = URLRequest(url: store.baseURL.appendingPathComponent("api/shell/threads/\(thread.id)/move"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["project_id": pid])
        let r = try? await DaemonClient.shared.data(for: req)
        if ((r?.1 as? HTTPURLResponse)?.statusCode ?? 0) != 200 {
            ToastCenter.shared.show(.error, "Could not change the workspace.")
        }
        await store.refreshShell()
        await check()
    }
}

/// ThreadWorkspaceFolder (« Change project folder » / « Choose a workspace folder »).
struct MacWorkspaceFolderSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    let store: FondationStoreViewModel
    let threadId: String
    let changeProject: Bool
    let onDone: () -> Void
    @State private var path = ""
    @State private var listing: MacBrowseListing?
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(changeProject ? "Change project folder" : "Choose a workspace folder").font(.system(size: 15, weight: .semibold))
            Text(store.shell?.environment.name ?? store.baseURL.host() ?? "Environment").font(.system(size: 12)).foregroundStyle(FStyle.fgMuted(scheme))
            if let error { Text(error).font(.system(size: 12)).foregroundStyle(FStyle.removed) }
            TextField("~/projects/my-app", text: $path)
                .textFieldStyle(.roundedBorder).font(.system(size: 12, design: .monospaced))
                .accessibilityLabel("Folder path")
            Text("Browse folders").font(.system(size: 11, weight: .semibold)).foregroundStyle(FStyle.fgMuted(scheme))
            List {
                if let l = listing, l.exists {
                    if let parent = l.parent, parent != l.path {
                        Button { path = parent } label: { Label("..", systemImage: "arrow.turn.left.up") }.buttonStyle(.plain)
                    }
                    ForEach(l.entries) { e in
                        Button { path = e.path } label: { Label(e.name, systemImage: "folder") }.buttonStyle(.plain)
                    }
                } else if let l = listing, !l.exists {
                    Text("This folder does not exist.").foregroundStyle(FStyle.fgMuted(scheme))
                }
            }
            .frame(minHeight: 220)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(busy ? "Saving…" : "Use folder") { Task { await use() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy || path.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(16)
        .frame(width: 460, height: 440)
        .task(id: path) { await browse() }
    }

    private func browse() async {
        var c = URLComponents(url: store.baseURL.appendingPathComponent("api/sources/browse"), resolvingAgainstBaseURL: false)
        if !path.isEmpty { c?.queryItems = [URLQueryItem(name: "path", value: path)] }
        guard let u = c?.url, let (d, _) = try? await DaemonClient.shared.data(from: u),
              let l = try? JSONDecoder().decode(MacBrowseListing.self, from: d) else { return }
        listing = l
        if path.isEmpty { path = l.path }
    }

    private func use() async {
        busy = true
        defer { busy = false }
        var req = URLRequest(url: store.baseURL.appendingPathComponent("api/threads/\(threadId)/workspace-folder"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["mode": changeProject ? "project-directory" : "directory",
                                                                   "path": path.trimmingCharacters(in: .whitespaces)])
        let r = try? await DaemonClient.shared.data(for: req)
        guard ((r?.1 as? HTTPURLResponse)?.statusCode ?? 0) == 200 else {
            error = r.flatMap { String(data: $0.0, encoding: .utf8) } ?? "Could not change the workspace."
            return
        }
        await store.refreshShell()
        onDone()
        dismiss()
    }
}
