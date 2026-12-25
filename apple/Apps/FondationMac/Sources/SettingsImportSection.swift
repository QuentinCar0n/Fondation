import FondationKit
import SwiftUI

/// Settings > Storage and diagnostics > Import : reprend les réglages d'une autre app
/// sur l'hôte du démon. Aperçu (dry run), import avec sauvegarde, annulation.
struct SettingsImportSection: View {
    @Bindable var store: FondationStoreViewModel
    @State private var preview: SettingsImportPlan?
    @State private var loading = false
    @State private var result: String?

    var body: some View {
        SSection("Import") {
            SRow("Import settings from another app", info: "Copy the settings of another coding app on this environment. Preview the changes first; the current values are saved and the import can be undone.") {
                HStack(spacing: 8) {
                    SConfirmButton(
                        title: "Undo import", destructive: false,
                        confirmTitle: "Undo the settings import?",
                        message: "Restores the values Fondation had before the first import, on this environment and in this app.",
                        confirmLabel: "Undo"
                    ) { Task { await undo() } }
                    SButton(loading ? "Loading…" : "Preview…") { Task { await load() } }
                        .disabled(loading)
                }
            }
            if let result {
                SRow("Last import", result, info: "Daemon values are shared with every app; app preferences are applied on this Mac and on iPhone when it connects.")
            }
        }
        .sheet(item: Binding(get: { preview.map { ImportPlanBox(plan: $0) } }, set: { if $0 == nil { preview = nil } })) { box in
            SettingsImportSheet(store: store, plan: box.plan) { summary in
                preview = nil
                result = summary
            }
        }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        if let p = await store.importSettings(dryRun: true) { preview = p } else { result = "Found no settings to import on this environment." }
    }

    private func undo() async {
        guard let n = await store.undoSettingsImport() else { result = "Undo failed."; return }
        let local = await ImportedClientPrefs.sync(store, platform: "mac")
        BrowserProfiles.shared.addRequestedProfiles()
        result = "Undone: \(n) environment values, \(local) app preferences restored."
    }
}

private struct ImportPlanBox: Identifiable {
    let plan: SettingsImportPlan
    var id: String { plan.importId }
}

struct SettingsImportSheet: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    let plan: SettingsImportPlan
    let done: (String?) -> Void
    @State private var applying = false
    @State private var showAll = false

    /// État d'une préférence de l'app : inchangée si la valeur locale est déjà la même.
    private func localStatus(_ e: SettingsImportEntry) -> String {
        guard e.status == "client" else { return e.status }
        if e.target == "ios_pref" { return "client" }
        guard let raw = e.rawValueJSON, let v = try? JSONSerialization.jsonObject(with: raw, options: .fragmentsAllowed),
              let cur = UserDefaults.standard.object(forKey: e.key) else { return "apply" }
        return (cur as AnyObject).isEqual(v) ? "unchanged" : "apply"
    }

    private var rows: [SettingsImportEntry] {
        showAll ? plan.entries : plan.entries.filter { ["apply", "client", "delegated"].contains(localStatus($0)) }
    }

    private var changes: Int { plan.entries.filter { ["apply"].contains(localStatus($0)) }.count }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Import settings from another app").textFont(16, weight: .semibold)
            Text("\(changes) changes from \(plan.sourceDir). Unchanged and unsupported settings are hidden.")
                .textFont(12.5).foregroundStyle(SettingsColors.muted(scheme))
            Toggle("Show every source setting", isOn: $showAll).toggleStyle(.checkbox).textFont(12.5)
            Table(rows) {
                TableColumn("Status") { e in Text(label(localStatus(e))).foregroundStyle(color(localStatus(e))) }.width(min: 80, ideal: 90, max: 110)
                TableColumn("Source setting") { e in Text(e.sourceKey).help(e.source) }.width(min: 160, ideal: 220)
                TableColumn("Source value") { e in Text(e.sourceValue).lineLimit(1).help(e.sourceValue) }.width(min: 80, ideal: 140)
                TableColumn("Fondation") { e in Text(e.key.isEmpty ? "-" : e.key).lineLimit(1).help(e.note) }.width(min: 160, ideal: 240)
                TableColumn("New value") { e in Text(e.value).lineLimit(1).help(e.value) }.width(min: 80, ideal: 140)
            }
            .textFont(12)
            .frame(minHeight: 360)
            HStack {
                SMuted("Values are saved before the import. Undo restores them.")
                Spacer()
                SButton("Cancel") { done(nil) }
                SButton(applying ? "Importing…" : "Import", prominent: true) { Task { await apply() } }
                    .disabled(applying)
            }
        }
        .padding(20)
        .frame(width: 900, height: 560)
    }

    private func apply() async {
        applying = true
        defer { applying = false }
        guard let p = await store.importSettings(dryRun: false) else { done("Import failed."); return }
        let local = await ImportedClientPrefs.sync(store, platform: "mac")
        BrowserProfiles.shared.addRequestedProfiles()
        await store.refreshProviders()
        done("\(p.applied) environment values, \(local) app preferences imported.")
    }

    private func label(_ s: String) -> String {
        switch s {
        case "apply": "Change"
        case "unchanged": "Same"
        case "client": "iPhone"
        case "delegated": "Recorded"
        case "skipped": "Kept"
        case "ui_state": "UI state"
        default: "Unsupported"
        }
    }

    private func color(_ s: String) -> Color {
        switch s {
        case "apply": SettingsColors.switchOn
        case "unchanged", "ui_state": SettingsColors.muted(scheme)
        default: SettingsColors.strong(scheme)
        }
    }
}
