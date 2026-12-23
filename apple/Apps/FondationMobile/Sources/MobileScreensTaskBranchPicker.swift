import FondationKit
import SwiftUI

// [ios-screens] iOS ScheduledTaskBranchPickerRouteScreen (features/settings/ScheduledTaskPickerScreens.tsx:126)
// sur BranchPickerScreen (NewTaskContextPickerScreens.tsx:493) : route SettingsScheduledTaskBranch, titre
// "Base branch", recherche "Find a branch" ("Clear branch search"), interrupteur "Start from remote", branches
// locales (badge CURRENT / DEFAULT, coche sur la branche choisie), "Loading branches…", "No matching branches",
// "No branches available", erreur + "Try again", "This project is no longer available.". Choisir revient au
// formulaire. "Start from remote" enregistre la branche en "origin/<nom>" comme le brouillon
// (MobileThreadDraftContext.swift).

struct MobileScreensTaskBranchPicker: View {
    @Bindable var store: FondationStoreViewModel
    let project: Project?
    let selected: String?
    let onPick: (String?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var refs: [GitBranchRef]?
    @State private var error: String?
    @State private var query = ""
    @State private var fromRemote = false

    private var local: String? { selected.map { $0.hasPrefix("origin/") ? String($0.dropFirst(7)) : $0 } }
    private var branches: [GitBranchRef] {
        let all = (refs ?? []).filter { !$0.isRemote }
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        return q.isEmpty ? all : all.filter { $0.name.lowercased().contains(q) }
    }
    /// scheduledTaskWorktreeBaseRef : sans choix, la branche par défaut du projet.
    private var checked: String? { local ?? project?.defaultBranch ?? refs?.first { $0.isCurrent && !$0.isRemote }?.name }

    var body: some View {
        FGroupedList {
            Section {
                Toggle("Start from remote", isOn: $fromRemote)
                    .onChange(of: fromRemote) { _, v in
                        if let b = local { onPick(v ? "origin/\(b)" : b) }
                    }
            }
            Section {
                if project == nil {
                    message("This project is no longer available.")
                } else if let error {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(error).foregroundStyle(MStyle.muted)
                        Button("Try again") { Task { await load() } }
                    }
                } else if refs == nil {
                    HStack(spacing: 8) { ProgressView(); Text("Loading branches…").foregroundStyle(MStyle.muted) }
                } else if branches.isEmpty {
                    message(query.isEmpty ? "No branches available" : "No matching branches")
                } else {
                    ForEach(branches) { b in
                        Button {
                            onPick(fromRemote ? "origin/\(b.name)" : b.name)
                            dismiss()
                        } label: {
                            HStack {
                                Image(systemName: "arrow.triangle.branch").foregroundStyle(MStyle.muted)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(b.name).foregroundStyle(MStyle.fg)
                                    if let badge = badge(b) {
                                        Text(badge).font(.scaled(11, weight: .medium)).foregroundStyle(MStyle.muted)
                                    }
                                }
                                Spacer()
                                if checked == b.name { Image(systemName: "checkmark").foregroundStyle(MStyle.primary) }
                            }
                        }
                        .accessibilityAddTraits(checked == b.name ? .isSelected : [])
                    }
                }
            }
        }
        .safeAreaInset(edge: .top) { searchField }
        .navigationTitle("Base branch")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { fromRemote = selected?.hasPrefix("origin/") ?? false }
        .task { await load() }
    }

    private func message(_ s: String) -> some View { Text(s).foregroundStyle(MStyle.muted) }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(MStyle.muted)
            TextField("Find a branch", text: $query)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            if !query.isEmpty {
                Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(MStyle.muted) }
                    .accessibilityLabel("Clear branch search")
            }
        }
        .padding(.horizontal, 10).frame(height: 36)
        .background(MStyle.chip, in: Capsule())
        .padding(.horizontal, 16).padding(.top, 6)
    }

    private func badge(_ b: GitBranchRef) -> String? {
        if b.isCurrent { return "CURRENT" }
        if b.name == (project?.defaultBranch ?? "main") { return "DEFAULT" }
        return nil
    }

    private func load() async {
        guard let project else { return }
        error = nil
        if UserDefaults.standard.string(forKey: "FONDATION_BRANCHES_SLOW") == "1" { try? await Task.sleep(for: .seconds(4)) }
        let url = store.baseURL.appendingPathComponent("api/projects/\(project.id)/git/refs")
        guard let (d, r) = try? await DaemonClient.shared.data(from: url) else { error = "Could not reach the environment."; return }
        guard (r as? HTTPURLResponse)?.statusCode == 200 else {
            let t = String(data: d, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            error = t.isEmpty ? "Could not load branches." : t
            return
        }
        refs = (try? JSONDecoder().decode([GitBranchRef].self, from: d)) ?? []
    }
}
