import FondationKit
import SwiftUI

// [threads-B2] ProjectCloneBanner.tsx (NewTaskDraftScreen draftControls) : clone en arrière-plan du projet
// choisi dans le brouillon. Démon : GET /api/projects/{id}/clone (phase cloning | failed | cancelled | done),
// POST …/clone/cancel et …/clone/retry (project_clone.rs).
// - en cours : « Cloning <nom> », bouton Cancel ;
// - annulé : « Cancelled cloning <nom> » (avertissement) ; échec : « Failed to clone <nom> » et l'erreur ;
//   puis « Remove project » et « Retry ». Un échec d'action ouvre une alerte (runCloneAction).

struct MobileThreadB2CloneStatus: Decodable, Equatable {
    let phase: String
    let message: String?
}

struct MobileThreadB2CloneBanner: View {
    @Bindable var store: FondationStoreViewModel
    let projectId: String?
    let projectName: String?
    @Environment(\.colorScheme) private var scheme
    @State private var status: MobileThreadB2CloneStatus?
    @State private var alert: (title: String, message: String)?

    var body: some View {
        VStack(spacing: 0) { // a stack, not a Group: the task of an empty Group never starts
            if let status, status.phase != "done", let name = projectName {
                if status.phase == "cloning" {
                    HStack(spacing: 12) {
                        ProgressView().controlSize(.small)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Cloning \(name)").textFont(14, weight: .medium).lineLimit(1)
                            Text(status.message ?? "Cloning repository").textFont(12)
                                .foregroundStyle(MStyle.muted).lineLimit(1)
                        }
                        Spacer(minLength: 8)
                        action("Cancel") { await run("Failed to cancel clone", "cancel") }
                    }
                    .padding(.horizontal, 14).padding(.vertical, 12)
                    .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(MStyle.card))
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(MStyle.border, lineWidth: 1))
                } else {
                    let cancelled = status.phase == "cancelled"
                    let fg: Color = cancelled ? MStyle.warning : MStyle.danger
                    VStack(alignment: .leading, spacing: 2) {
                        Text(cancelled ? "Cancelled cloning \(name)" : "Failed to clone \(name)")
                            .textFont(14, weight: .medium).foregroundStyle(fg).lineLimit(1)
                        if let m = status.message, !m.isEmpty {
                            Text(m).textFont(12).foregroundStyle(MStyle.danger).lineLimit(3)
                        }
                        HStack(spacing: 8) {
                            Spacer()
                            action("Remove project") { await remove() }
                            action("Retry") { await run("Failed to retry clone", "retry") }
                        }
                        .padding(.top, 8)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 12)
                    .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(fg.opacity(0.1)))
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(fg.opacity(0.35), lineWidth: 1))
                }
            }
        }
        .padding(.horizontal, 4).padding(.bottom, (status?.phase ?? "done") == "done" ? 0 : 8)
        .task(id: projectId) { await poll() }
        .alert(alert?.title ?? "", isPresented: Binding(get: { alert != nil }, set: { if !$0 { alert = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(alert?.message ?? "") }
    }

    private func action(_ label: String, _ run: @escaping () async -> Void) -> some View {
        Button { Task { await run() } } label: {
            Text(label).textFont(14, weight: .medium).foregroundStyle(MStyle.fg)
                .padding(.horizontal, 12).frame(minHeight: 32)
                .background(Capsule().fill(MStyle.fg.opacity(0.08)))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func poll() async {
        status = nil
        guard let projectId else { return }
        while !Task.isCancelled {
            await refresh(projectId)
            guard let s = status, s.phase != "done" else { return }
            try? await Task.sleep(for: .seconds(status?.phase == "cloning" ? 1 : 3))
        }
    }

    private func refresh(_ projectId: String) async {
        let url = store.baseURL.appendingPathComponent("api/projects/\(projectId)/clone")
        guard let (d, r) = try? await DaemonClient.shared.data(from: url), (r as? HTTPURLResponse)?.statusCode == 200 else { return }
        let s = try? JSONDecoder().decode(MobileThreadB2CloneStatus?.self, from: d)
        if s != status { status = s ?? nil }
    }

    private func run(_ title: String, _ verb: String) async {
        guard let projectId else { return }
        var req = URLRequest(url: store.baseURL.appendingPathComponent("api/projects/\(projectId)/clone/\(verb)"))
        req.httpMethod = "POST"
        let res = try? await DaemonClient.shared.data(for: req)
        let code = (res?.1 as? HTTPURLResponse)?.statusCode ?? 0
        if !(200..<300).contains(code) {
            let text = res.flatMap { String(data: $0.0, encoding: .utf8) }?.trimmingCharacters(in: .whitespacesAndNewlines)
            alert = (title, text?.isEmpty == false ? text! : "An error occurred.")
        }
        await refresh(projectId)
    }

    private func remove() async {
        guard let projectId else { return }
        let code = await store.deleteProject(projectId)
        if !(200..<300).contains(code) {
            alert = ("Failed to remove project", "An error occurred.")
        }
    }
}
