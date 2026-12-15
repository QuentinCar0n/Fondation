import FondationKit
import SwiftUI

// Wave 4A, réglages généraux :
// - portée checkout de la barre « Applying settings for » (T3 settingsLayout « Checkout scope ») :
//   « All checkouts », « Search checkouts », « No matches found. » ;
// - Labs > Workflows : « Skipped runs kept » (T3 `workflowSkippedRunsKept`, défaut 500).

/// Checkout choisi dans la barre de portée, gardé par projet (`<projectId>|<chemin>`).
enum SCheckoutScope {
    static let key = "pref.settings.scopeCheckout"

    /// Chemin du checkout choisi pour ce projet, nil pour « All checkouts ».
    static func selectedPath(for projectId: String) -> String? {
        guard let raw = UserDefaults.standard.string(forKey: key) else { return nil }
        let parts = raw.split(separator: "|", maxSplits: 1).map(String.init)
        guard parts.count == 2, parts[0] == projectId, !parts[1].isEmpty else { return nil }
        return parts[1]
    }

    /// Racine où lire le `t3.json` d'un projet : le checkout choisi s'il y en a un, sinon le dépôt.
    static func root(for project: Project?) -> String? {
        guard let project else { return nil }
        return selectedPath(for: project.id) ?? project.rootPath
    }

    struct Checkout: Identifiable, Hashable {
        let path: String
        let branch: String?
        let isMain: Bool
        var id: String { path }
        var title: String { branch ?? (path as NSString).lastPathComponent }
    }

    /// `git worktree list --porcelain` dans la racine du projet (lecture seule, sans shell).
    static func list(root: String) async -> [Checkout] {
        let (status, out) = await SSHDeviceSourceCheck.run("/usr/bin/git", ["-C", root, "worktree", "list", "--porcelain"])
        guard status == 0 else { return [Checkout(path: root, branch: nil, isMain: true)] }
        var result: [Checkout] = []
        var path: String?
        var branch: String?
        func flush() {
            if let p = path { result.append(Checkout(path: p, branch: branch, isMain: result.isEmpty)) }
            path = nil
            branch = nil
        }
        for line in out.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("worktree ") {
                flush()
                path = String(line.dropFirst("worktree ".count))
            } else if line.hasPrefix("branch ") {
                branch = String(line.dropFirst("branch ".count)).replacingOccurrences(of: "refs/heads/", with: "")
            } else if line.isEmpty {
                flush()
            }
        }
        flush()
        return result
    }
}

/// Puce « All checkouts » de la barre de portée, avec recherche (T3 settingsLayout).
struct SCheckoutScopeChip: View {
    @Environment(\.colorScheme) private var scheme
    let project: Project
    @AppStorage(SCheckoutScope.key) private var raw = ""
    @State private var open = false
    @State private var query = ""
    @State private var checkouts: [SCheckoutScope.Checkout] = []

    private var selected: SCheckoutScope.Checkout? {
        guard let p = SCheckoutScope.selectedPath(for: project.id) else { return nil }
        return checkouts.first { $0.path == p } ?? SCheckoutScope.Checkout(path: p, branch: nil, isMain: false)
    }

    private var filtered: [SCheckoutScope.Checkout] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return checkouts }
        return checkouts.filter { $0.title.lowercased().contains(q) || $0.path.lowercased().contains(q) }
    }

    var body: some View {
        Button { open.toggle() } label: {
            SScopeChip(text: selected?.title ?? "All checkouts", icon: "git-branch")
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Checkout scope: \(selected?.title ?? "All checkouts")")
        .popover(isPresented: $open, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 4) {
                STextField(placeholder: "Search checkouts", text: $query, width: 240)
                    .accessibilityLabel("Search checkouts")
                    .padding(.bottom, 4)
                if query.isEmpty { item(title: "All checkouts", detail: "", isOn: selected == nil) { raw = "" } }
                ForEach(filtered) { c in
                    item(title: c.title, detail: c.isMain ? "Main checkout" : c.path, isOn: selected?.path == c.path) {
                        raw = "\(project.id)|\(c.path)"
                    }
                }
                if filtered.isEmpty && !query.isEmpty {
                    SMuted("No matches found.").padding(.vertical, 6).padding(.horizontal, 6)
                }
            }
            .padding(10)
            .frame(width: 260)
        }
        .task(id: project.id) { checkouts = await SCheckoutScope.list(root: project.rootPath) }
    }

    private func item(title: String, detail: String, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button {
            action()
            open = false
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold)).opacity(isOn ? 1 : 0)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(SFont.ui(13)).foregroundStyle(SettingsColors.strong(scheme)).lineLimit(1)
                    if !detail.isEmpty {
                        Text(detail).font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme)).lineLimit(1).truncationMode(.middle)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6).padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? [.isButton, .isSelected] : .isButton)
    }
}

/// Labs > Workflows : nombre de runs « skipped » gardés (réglage serveur `workflowSkippedRunsKept`).
struct SkippedRunsKeptRow: View {
    @Bindable var store: FondationStoreViewModel
    static let kvKey = "workflowSkippedRunsKept"
    static let defaultValue = 500
    @State private var value = SkippedRunsKeptRow.defaultValue
    @State private var loaded = false

    var body: some View {
        SRow("Skipped runs kept", "How many skipped workflow runs this environment keeps in its run history, newest first.") {
            SStepper(value: Binding(get: { value }, set: { v in
                value = v
                MacKV.write(store, Self.kvKey, v)
            }), range: 0...5000, step: 50, label: "Skipped runs kept")
        }
        .titleExtra {
            SResetIcon(value != Self.defaultValue, label: "Reset skipped runs kept to default") {
                value = Self.defaultValue
                Task { await MacKV.remove(store, Self.kvKey) }
            }
        }
        .task {
            guard !loaded else { return }
            loaded = true
            value = MacKV.cached(store, Self.kvKey, as: Int.self) ?? Self.defaultValue
            if let r = await MacKV.read(store, Self.kvKey, as: Int.self) { value = r ?? Self.defaultValue }
        }
    }
}
