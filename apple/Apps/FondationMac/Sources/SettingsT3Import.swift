import FondationKit
import SwiftUI

/// Settings > Storage and diagnostics > Import : reprend les réglages de T3 Code (`~/.t3/userdata`
/// de l'hôte du démon). Aperçu (dry run), import avec sauvegarde, annulation.
struct T3ImportSection: View {
    @Bindable var store: FondationStoreViewModel
    @State private var preview: T3ImportPlan?
    @State private var loading = false
    @State private var result: String?

    var body: some View {
        SSection("Import") {
            SRow("Import settings from T3", "Copy the settings of T3 Code on this environment. Preview the changes first; the current values are saved and the import can be undone.") {
                HStack(spacing: 8) {
                    SConfirmButton(
                        title: "Undo import", destructive: false,
                        confirmTitle: "Undo the T3 settings import?",
                        message: "Restores the values Fondation had before the first import, on this environment and in this app.",
                        confirmLabel: "Undo"
                    ) { Task { await undo() } }
                    SButton(loading ? "Loading…" : "Preview…") { Task { await load() } }
                        .disabled(loading)
                }
            }
            if let result {
                SDisclosureRow(title: "Last import", value: result) {
                    SMuted("Daemon values are shared with every app; app preferences are applied on this Mac and on iPhone when it connects.")
                }
            }
        }
        .sheet(item: Binding(get: { preview.map { T3PlanBox(plan: $0) } }, set: { if $0 == nil { preview = nil } })) { box in
            T3ImportSheet(store: store, plan: box.plan) { summary in
                preview = nil
                result = summary
            }
        }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        if let p = await store.importT3Settings(dryRun: true) { preview = p } else { result = "Could not read the T3 settings on this environment." }
    }

    private func undo() async {
        guard let n = await store.undoT3SettingsImport() else { result = "Undo failed."; return }
        let local = await T3ClientPrefs.sync(store, platform: "mac")
        result = "Undone: \(n) environment values, \(local) app preferences restored."
    }
}

private struct T3PlanBox: Identifiable {
    let plan: T3ImportPlan
    var id: String { plan.importId }
}

struct T3ImportSheet: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    let plan: T3ImportPlan
    let done: (String?) -> Void
    @State private var applying = false
    @State private var showAll = false

    /// État d'une préférence de l'app : inchangée si la valeur locale est déjà la même.
    private func localStatus(_ e: T3ImportEntry) -> String {
        guard e.status == "client" else { return e.status }
        if e.target == "ios_pref" { return "client" }
        guard let raw = e.rawValueJSON, let v = try? JSONSerialization.jsonObject(with: raw, options: .fragmentsAllowed),
              let cur = UserDefaults.standard.object(forKey: e.key) else { return "apply" }
        return (cur as AnyObject).isEqual(v) ? "unchanged" : "apply"
    }

    private var rows: [T3ImportEntry] {
        showAll ? plan.entries : plan.entries.filter { ["apply", "client", "delegated"].contains(localStatus($0)) }
    }

    private var changes: Int { plan.entries.filter { ["apply"].contains(localStatus($0)) }.count }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Import settings from T3").font(.system(size: 16, weight: .semibold))
            Text("\(changes) changes from \(plan.t3Dir). Unchanged and unsupported settings are hidden.")
                .font(.system(size: 12.5)).foregroundStyle(SettingsColors.muted(scheme))
            Toggle("Show every T3 setting", isOn: $showAll).toggleStyle(.checkbox).font(.system(size: 12.5))
            Table(rows) {
                TableColumn("Status") { e in Text(label(localStatus(e))).foregroundStyle(color(localStatus(e))) }.width(min: 80, ideal: 90, max: 110)
                TableColumn("T3 setting") { e in Text(e.t3Key).help(e.source) }.width(min: 160, ideal: 220)
                TableColumn("T3 value") { e in Text(e.t3Value).lineLimit(1).help(e.t3Value) }.width(min: 80, ideal: 140)
                TableColumn("Fondation") { e in Text(e.key.isEmpty ? "-" : e.key).lineLimit(1).help(e.note) }.width(min: 160, ideal: 240)
                TableColumn("New value") { e in Text(e.value).lineLimit(1).help(e.value) }.width(min: 80, ideal: 140)
            }
            .font(.system(size: 12))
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
        guard let p = await store.importT3Settings(dryRun: false) else { done("Import failed."); return }
        let local = await T3ClientPrefs.sync(store, platform: "mac")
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
