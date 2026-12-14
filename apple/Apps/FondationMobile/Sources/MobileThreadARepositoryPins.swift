import FondationKit
import SwiftUI

// [threads-A] Dépôts épinglés au fil (T3 state/thread-repository-pins.ts, ThreadRepositoryRows.tsx
// « Other repositories… », GitOverviewSheet.tsx:553) : un dépôt suivi par le projet peut être épinglé au
// fil pour la session ; sa feuille Git propose « Remove from this thread » / « The repository stays
// tracked by the project ». Comme T3, les épingles ne survivent pas à un relancement.

struct MobileThreadARepository: Decodable, Hashable, Identifiable {
    let name: String
    let relativePath: String
    let repositoryPath: String
    var id: String { repositoryPath }
    enum CodingKeys: String, CodingKey { case name, relativePath = "relative_path", repositoryPath = "repository_path" }
}

@MainActor
@Observable
final class MobileThreadARepositoryPins {
    static let shared = MobileThreadARepositoryPins()
    private(set) var pins: [String: [MobileThreadARepository]] = [:]
    /// Repositories each project tracks (GET /api/projects/{id}/repositories).
    private(set) var tracked: [String: [MobileThreadARepository]] = [:]

    func loadTracked(store: FondationStoreViewModel, projectId: String) async {
        let url = store.baseURL.appendingPathComponent("api/projects/\(projectId)/repositories")
        if let (d, r) = try? await URLSession.shared.data(from: url), (r as? HTTPURLResponse)?.statusCode == 200,
           let list = try? JSONDecoder().decode([MobileThreadARepository].self, from: d) {
            tracked[projectId] = list
        }
    }

    func pinned(_ threadId: String) -> [MobileThreadARepository] { pins[threadId] ?? [] }
    func pin(_ threadId: String, _ repo: MobileThreadARepository) {
        guard !pinned(threadId).contains(repo) else { return }
        pins[threadId, default: []].append(repo)
    }
    func unpin(_ threadId: String, _ path: String) {
        pins[threadId]?.removeAll { $0.repositoryPath == path }
    }
}

/// Section « Repositories » de la feuille Git.
struct MobileThreadARepositoriesSection: View {
    let store: FondationStoreViewModel
    let threadId: String
    let projectId: String
    @State private var pins = MobileThreadARepositoryPins.shared
    private var tracked: [MobileThreadARepository] { pins.tracked[projectId] ?? [] }
    @State private var pickerOpen = false

    private var others: [MobileThreadARepository] {
        tracked.filter { $0.relativePath != "." && !pins.pinned(threadId).contains($0) }
    }

    var body: some View {
        Group {
            if !tracked.filter({ $0.relativePath != "." }).isEmpty {
                Section("Repositories") {
                    ForEach(pins.pinned(threadId)) { repo in
                        NavigationLink {
                            MobileThreadAPinnedRepositorySheet(threadId: threadId, repo: repo)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(repo.name).font(.system(size: 15)).foregroundStyle(T3M.fg)
                                Text(repo.relativePath).font(.system(size: 12)).foregroundStyle(T3M.muted)
                            }
                        }
                    }
                    if !others.isEmpty {
                        Button { pickerOpen.toggle() } label: {
                            Label {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Other repositories…").font(.system(size: 15)).foregroundStyle(T3M.fg)
                                    if !pickerOpen {
                                        Text("Add a tracked repository to this thread").font(.system(size: 12)).foregroundStyle(T3M.muted)
                                    }
                                }
                            } icon: { Image(systemName: "folder.badge.plus").foregroundStyle(T3M.fg) }
                        }
                        if pickerOpen {
                            ForEach(others) { repo in
                                Button {
                                    pins.pin(threadId, repo)
                                    pickerOpen = false
                                } label: {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(repo.name).font(.system(size: 15)).foregroundStyle(T3M.fg)
                                        Text(repo.relativePath).font(.system(size: 12)).foregroundStyle(T3M.muted)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

/// Feuille Git d'un dépôt épinglé : les lignes propres au fil restent fermées, il reste « Remove from this thread ».
struct MobileThreadAPinnedRepositorySheet: View {
    let threadId: String
    let repo: MobileThreadARepository
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            Section {
                Button {
                    MobileThreadARepositoryPins.shared.unpin(threadId, repo.repositoryPath)
                    dismiss()
                } label: {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Remove from this thread").font(.system(size: 15)).foregroundStyle(T3M.fg)
                            Text("The repository stays tracked by the project").font(.system(size: 12)).foregroundStyle(T3M.muted)
                        }
                    } icon: { Image(systemName: "pin.slash").foregroundStyle(T3M.fg) }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(repo.name)
        .navigationBarTitleDisplayMode(.inline)
    }
}
