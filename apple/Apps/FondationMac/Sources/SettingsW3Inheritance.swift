import AppKit
import FondationKit
import SwiftUI

// Héritage des réglages par projet (T3 settingsLayout `SettingInheritance`) :
// - portée projet : « Overridden for this project » + remise à l'héritage, sinon « Inherited from the
//   repository's t3.json » quand le t3.json du projet fixe la valeur, sinon « Inherited from environment » ;
// - portée « All projects » : « Overridden by » + les projets qui surchargent, « Reset it » / « Reset all » ;
// - préférences d'appareil vues depuis un projet : « Saved on this device. Select All projects to change it. »
// Les surcharges sont les clés KV du démon `settings.project.<id>.<nom>` (auto_settle.rs, agent_browser.rs).

/// Surcharges présentes par clé de réglage, lues dans le KV du démon pour chaque projet.
@MainActor
@Observable
final class ProjectOverrideIndex {
    static let shared = ProjectOverrideIndex()
    /// nom du réglage -> ids des projets qui le surchargent.
    private(set) var overriding: [String: Set<String>] = [:]

    static func key(_ name: String, _ project: String) -> String { "settings.project.\(project).\(name)" }

    func isOverridden(_ name: String, _ project: String) -> Bool { overriding[name]?.contains(project) == true }

    /// Relit les clés `names` pour chaque projet (cache affiché d'abord, puis le démon).
    func refresh(_ store: FondationStoreViewModel, names: [String]) async {
        let projects = store.shell?.projects ?? []
        for n in names {
            var set = Set(projects.filter { MacKV.cached(store, Self.key(n, $0.id)) != nil }.map(\.id))
            overriding[n] = set
            for p in projects {
                switch await MacKV.read(store, Self.key(n, p.id)) {
                case .value: set.insert(p.id)
                case .absent: set.remove(p.id)
                case .failed: break
                }
            }
            overriding[n] = set
        }
    }

    /// Une écriture de projet devient une surcharge tout de suite (sans attendre la relecture).
    func noteWrite(_ names: [String], _ project: String) {
        guard !project.isEmpty else { return }
        for n in names { overriding[n, default: []].insert(project) }
    }

    func reset(_ store: FondationStoreViewModel, names: [String], projects: [String]) async {
        for p in projects {
            for n in names {
                await MacKV.remove(store, Self.key(n, p))
                overriding[n]?.remove(p)
            }
        }
    }
}

/// Valeur d'un champ du `t3.json` à la racine du projet (T3 `t3ProjectFile.ts`), nil si absent.
enum ProjectT3File {
    static func value(_ field: String, root: String?) -> Any? {
        guard let root, let data = FileManager.default.contents(atPath: (root as NSString).appendingPathComponent("t3.json")),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return obj[field]
    }
}

/// Bouton d'héritage placé après le titre d'une ligne de réglage serveur.
struct SInheritance: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    let scopeProject: String
    /// Noms des réglages de la ligne (`autoSettleMerged`…).
    let names: [String]
    /// Champ du t3.json qui peut fixer la valeur pour le dépôt (`worktreeSubmodules`).
    var t3jsonField: String? = nil
    /// Appelé après une remise à l'héritage (la page relit ses valeurs).
    var onReset: () -> Void = {}
    @State private var index = ProjectOverrideIndex.shared
    @State private var open = false

    private var projects: [Project] { store.shell?.projects ?? [] }
    private var overridden: Bool { names.contains { index.isOverridden($0, scopeProject) } }
    private var overriders: [Project] {
        projects.filter { p in names.contains { index.isOverridden($0, p.id) } }
    }
    private var fromT3File: Bool {
        guard let f = t3jsonField else { return false }
        return ProjectT3File.value(f, root: SCheckoutScope.root(for: projects.first { $0.id == scopeProject })) != nil
    }

    private var summary: String {
        if overridden { return "Overridden for this project" }
        if fromT3File { return "Inherited from the repository's t3.json" }
        return "Inherited from environment"
    }

    var body: some View {
        HStack(spacing: 2) {
            if scopeProject.isEmpty {
                if !overriders.isEmpty { overriddenByMenu }
            } else {
                Button { open.toggle() } label: {
                    LucideIcon(name: "layers", size: 12)
                        .foregroundStyle(overridden ? T3SettingsView.accent : SettingsColors.muted(scheme))
                        .frame(width: 18, height: 18).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(summary)
                .accessibilityLabel("\(summary). Show where this value comes from")
                .popover(isPresented: $open, arrowEdge: .bottom) {
                    Text(summary).font(SFont.ui(12)).padding(12).frame(width: 240, alignment: .leading)
                }
                if overridden {
                    Button {
                        Task {
                            await index.reset(store, names: names, projects: [scopeProject])
                            onReset()
                        }
                    } label: {
                        LucideIcon(name: "rotate-ccw", size: 12).foregroundStyle(SettingsColors.muted(scheme))
                            .frame(width: 18, height: 18).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Reset to inherited value")
                    .accessibilityLabel("Reset override to default")
                }
            }
        }
        .task(id: scopeProject) { await index.refresh(store, names: names) }
    }

    /// Portée « All projects » : la valeur de l'environnement ne vaut pas pour ces projets.
    private var overriddenByMenu: some View {
        // Named, typed String: the inline `"..." + map.joined` in two modifiers took 2.7 s to type-check.
        let summary: String = "Overridden by " + overriders.map(\.name).joined(separator: ", ")
        return Menu {
            Section("Overridden by") {
                ForEach(overriders) { p in Text(p.name) }
            }
            Button(overriders.count == 1 ? "Reset it" : "Reset all") {
                Task {
                    await index.reset(store, names: names, projects: overriders.map(\.id))
                    onReset()
                }
            }
        } label: {
            HStack(spacing: 3) {
                LucideIcon(name: "git-branch", size: 11)
                Text("\(overriders.count)").font(SFont.ui(11, .medium))
            }
            .foregroundStyle(T3SettingsView.accent)
            .padding(.horizontal, 5).frame(height: 18)
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .help(summary)
        .accessibilityLabel(summary)
    }
}

/// Note des préférences d'appareil quand un projet est choisi : elles ne se surchargent pas par projet.
struct SDeviceScopeNote: View {
    @Environment(\.colorScheme) private var scheme
    let scopeProject: String
    var body: some View {
        if !scopeProject.isEmpty {
            HStack(spacing: 6) {
                LucideIcon(name: "smartphone", size: 12)
                Text("Saved on this device. Select All projects to change it.").font(SFont.ui(12))
            }
            .foregroundStyle(SettingsColors.muted(scheme))
            .padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
