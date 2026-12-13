import SwiftUI
import FondationKit

// T3 apps/mobile/src/features/threads/ThreadWorkspaceSheet.tsx :
// - MissingWorkspaceCard : "Workspace folder missing" + chemin, "Change project folder" (dossier du projet)
//   ou "Choose folder" (worktree), "Continue without project", "Check again" / "Checking…" ;
// - ThreadWorkspaceSheet : "Continue without project" ("This thread will continue in an empty folder. Its
//   conversation stays here." + "Continue") ou "Move thread to project" ("The conversation stays with the
//   thread. Files stay in their current folder.", "Current folder", projets, "No project", "Move thread") ;
//   échec : "Could not change the workspace.".
// Démon : GET /api/threads/{id}/workspace (worktree_setup.rs) ; déplacement = update_thread project_id ;
// sans projet = projet intégré "No project" (POST /api/shell/no-project).

struct MobileThreadWorkspaceInfo: Decodable, Equatable {
    let path: String
    let exists: Bool
    let changeProject: Bool
    let projectId: String
    enum CodingKeys: String, CodingKey {
        case path, exists
        case changeProject = "change_project"
        case projectId = "project_id"
    }
}

enum MobileThreadWorkspaceMode: String, Identifiable {
    case project, scratch
    var id: String { rawValue }
}

@MainActor
enum MobileThreadWorkspaceAPI {
    static func fetch(_ store: FondationStoreViewModel, threadId: String) async -> MobileThreadWorkspaceInfo? {
        let url = store.baseURL.appendingPathComponent("api/threads/\(threadId)/workspace")
        guard let (data, resp) = try? await URLSession.shared.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(MobileThreadWorkspaceInfo.self, from: data)
    }

    /// Message d'un refus du démon : corps texte, ou champ "error" / "message" d'un corps JSON.
    static func daemonMessage(_ data: Data) -> String? {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let m = (obj["error"] as? String) ?? (obj["message"] as? String)
            return m?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmptyB
        }
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmptyB
    }

    /// Renvoie nil si le déplacement a réussi, sinon le message d'erreur.
    static func move(_ store: FondationStoreViewModel, threadId: String, toProject target: String?) async -> String? {
        var projectId = target
        if projectId == nil {
            var req = URLRequest(url: store.baseURL.appendingPathComponent("api/shell/no-project"))
            req.httpMethod = "POST"
            guard let (data, resp) = try? await URLSession.shared.data(for: req),
                  (resp as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) == true,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let id = obj["project_id"] as? String else { return "Could not change the workspace." }
            projectId = id
        }
        let body: [String: Any] = [
            "idempotency_key": "k_\(UUID().uuidString)",
            "command": [
                "type": "update_thread", "thread_id": threadId, "title": NSNull(), "provider_instance_id": NSNull(),
                "model_id": NSNull(), "runtime_mode": NSNull(), "interaction_mode": NSNull(), "pinned": NSNull(),
                "group_name": NSNull(), "project_id": projectId as Any,
            ] as [String: Any],
        ]
        var req = URLRequest(url: store.baseURL.appendingPathComponent("api/dispatch"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse else { return "Could not change the workspace." }
        // [threads-B] T3 ThreadWorkspaceSheet : errorDisplayMessage(échec) ?? "Could not change the workspace." :
        // le texte du refus du démon (dossier du projet introuvable, projet inconnu) s'affiche s'il existe.
        guard (200..<300).contains(http.statusCode) else { return daemonMessage(data) ?? "Could not change the workspace." }
        await store.refreshShell()
        return nil
    }
}

/// T3 `MissingWorkspaceCard`.
struct MobileMissingWorkspaceCard: View {
    let info: MobileThreadWorkspaceInfo
    let checking: Bool
    let canMove: Bool
    let onChooseFolder: () -> Void
    let onContinueWithout: () -> Void
    let onCheckAgain: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Workspace folder missing").font(.system(size: 15, weight: .medium)).foregroundStyle(T3M.warning)
                .accessibilityAddTraits(.isHeader)
            Text(info.path).font(.system(size: 12, design: .monospaced)).foregroundStyle(T3M.warning)
                .textSelection(.enabled)
            if canMove {
                VStack(alignment: .leading, spacing: 8) {
                    pill(info.changeProject ? "Change project folder" : "Choose folder", action: onChooseFolder)
                    pill("Continue without project", action: onContinueWithout)
                }
            }
            Button(action: onCheckAgain) {
                Text(checking ? "Checking…" : "Check again").font(.system(size: 16, weight: .medium)).foregroundStyle(T3M.primary)
                    .padding(.horizontal, 24).frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(checking)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(T3M.warning.opacity(0.1), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(T3M.warning.opacity(0.35)))
        .padding(.bottom, 8)
        .accessibilityElement(children: .contain)
    }

    private func pill(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 16, weight: .medium)).foregroundStyle(T3M.fg).fixedSize()
                .padding(.horizontal, 24).frame(minHeight: 44)
                .background(T3M.groupedCard, in: Capsule()).contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// T3 `ThreadWorkspaceSheet`.
struct MobileThreadWorkspaceSheet: View {
    @Bindable var store: FondationStoreViewModel
    let thread: ThreadSummary
    let mode: MobileThreadWorkspaceMode
    let currentFolder: String?
    @Environment(\.dismiss) private var dismiss
    /// nil = rien, "" = No project, sinon id du projet.
    @State private var selection: String?
    @State private var pending = false
    @State private var error: String?

    private var projects: [Project] {
        (store.shell?.projects ?? []).filter {
            $0.id != "prj_no_project" && ($0.id != thread.projectId || thread.worktreePath != nil)
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(mode == .scratch
                         ? "This thread will continue in an empty folder. Its conversation stays here."
                         : "The conversation stays with the thread. Files stay in their current folder.")
                        .font(.system(size: 14)).foregroundStyle(T3M.muted)
                    if mode == .project, let currentFolder {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Current folder").font(.system(size: 15, weight: .medium)).foregroundStyle(T3M.fg)
                            Text(currentFolder).font(.system(size: 12, design: .monospaced)).foregroundStyle(T3M.muted)
                        }
                    }
                    if mode == .project {
                        VStack(spacing: 8) {
                            ForEach(projects) { p in radio(p.name, detail: p.rootPath, id: p.id) }
                            if thread.projectId != "prj_no_project" { radio("No project", detail: nil, id: "") }
                        }
                    }
                    if let error {
                        Text(error).font(.system(size: 14)).foregroundStyle(T3M.danger)
                            .accessibilityAddTraits(.isStaticText)
                    }
                    Button { Task { await submit() } } label: {
                        Group {
                            if pending { ProgressView() } else {
                                Text(mode == .scratch ? "Continue" : "Move thread").font(.system(size: 16, weight: .medium))
                            }
                        }
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(T3M.primary, in: Capsule())
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(pending || (mode == .project && selection == nil))
                    .opacity(mode == .project && selection == nil ? 0.5 : 1)
                    .accessibilityLabel(mode == .scratch ? "Continue" : "Move thread")
                }
                .padding(.horizontal, 20).padding(.top, 16).padding(.bottom, 16)
            }
            .navigationTitle(mode == .scratch ? "Continue without project" : "Move thread to project")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }.accessibilityLabel("Close")
                }
            }
        }
    }

    private func radio(_ title: String, detail: String?, id: String) -> some View {
        let checked = selection == id
        return Button { selection = id } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 15, weight: .medium)).foregroundStyle(T3M.fg)
                if let detail { Text(detail).font(.system(size: 12, design: .monospaced)).foregroundStyle(T3M.muted).lineLimit(1) }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(checked ? T3M.groupedCard : .clear, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(checked ? T3M.primary : T3M.border))
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .disabled(pending)
        .accessibilityAddTraits(checked ? [.isSelected] : [])
        .accessibilityLabel(title)
    }

    private func submit() async {
        let target: String? = mode == .scratch || selection == "" ? nil : selection
        if mode == .project && selection == nil { return }
        pending = true
        error = nil
        let failure = await MobileThreadWorkspaceAPI.move(store, threadId: thread.id, toProject: target)
        pending = false
        if let failure { error = failure } else { dismiss() }
    }
}

extension String {
    /// [threads-B] nil pour une chaîne vide.
    var nilIfEmptyB: String? { isEmpty ? nil : self }
}
