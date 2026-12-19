import FondationKit
import SwiftUI

// Wave 4A, Providers > Models (T3 AddProviderInstanceDialog / ProviderModelsSection) :
// - « Shown in picker » / « Hidden from picker » par modèle ;
// - « Edit name and options » d'un modèle personnalisé : nom, options du composer (« Custom option »,
//   « Option label », « Option type », « Choice value »), « Copy from… » un modèle intégré, contrôles T3.
// Rangé dans le KV `provider-model-meta.<instance>` de l'environnement, partagé avec les autres appareils.

struct CustomModelOptionW4: Codable, Hashable, Identifiable {
    struct Choice: Codable, Hashable, Identifiable {
        var id = UUID().uuidString
        var value = ""
        var label = ""
    }
    var id = UUID().uuidString
    var key = ""
    var label = ""
    /// `select` (liste de choix) ou `boolean` (interrupteur).
    var type = "select"
    var choices: [Choice] = []
    var defaultChoice: String?
}

struct ProviderModelMetaW4: Codable, Hashable {
    var name: String?
    var hidden = false
    var options: [CustomModelOptionW4] = []
}

@MainActor
enum ProviderModelMetaStore {
    static func key(_ instanceId: String) -> String { "provider-model-meta.\(instanceId)" }

    static func cached(_ store: FondationStoreViewModel, _ instanceId: String) -> [String: ProviderModelMetaW4] {
        MacKV.cached(store, key(instanceId), as: [String: ProviderModelMetaW4].self) ?? [:]
    }

    static func load(_ store: FondationStoreViewModel, _ instanceId: String) async -> [String: ProviderModelMetaW4]? {
        guard let r = await MacKV.read(store, key(instanceId), as: [String: ProviderModelMetaW4].self) else { return nil }
        return r ?? [:]
    }

    static func save(_ store: FondationStoreViewModel, _ instanceId: String, _ meta: [String: ProviderModelMetaW4]) {
        let clean = meta.filter { $0.value != ProviderModelMetaW4() }
        MacKV.write(store, key(instanceId), clean)
    }

    /// Contrôles T3 de l'éditeur : chaque option a un libellé, une liste a au moins un choix.
    static func validate(_ options: [CustomModelOptionW4]) -> String? {
        for (i, o) in options.enumerated() {
            if o.label.trimmingCharacters(in: .whitespaces).isEmpty { return "Option \(i + 1) needs a label." }
            if o.type == "select" && !o.choices.contains(where: { !$0.value.trimmingCharacters(in: .whitespaces).isEmpty }) {
                return "Option \(i + 1) needs at least one choice."
            }
        }
        return nil
    }

    /// Options d'un modèle intégré, prêtes à copier (« Copy from… »).
    static func options(from m: ModelDescriptor) -> [CustomModelOptionW4] {
        var out: [CustomModelOptionW4] = (m.options ?? []).map { o in
            CustomModelOptionW4(key: o.id, label: o.label ?? o.id, type: "select",
                                choices: o.choices.map { .init(value: $0.id, label: $0.label) }, defaultChoice: o.defaultChoice)
        }
        if out.isEmpty, let efforts = m.efforts, !efforts.isEmpty {
            out.append(CustomModelOptionW4(key: "effort", label: "Reasoning", type: "select",
                                           choices: efforts.map { .init(value: $0, label: ReasoningEffort(rawValue: $0)?.title ?? $0.capitalized) },
                                           defaultChoice: m.defaultEffort))
        }
        if m.supportsFastMode == true { out.append(CustomModelOptionW4(key: "fastMode", label: "Fast mode", type: "boolean")) }
        return out
    }

    /// Niveaux « Thinking » d'un agent Pi (T3 : Off, Minimal, Low, Medium, High).
    static var thinkingTemplate: CustomModelOptionW4 {
        CustomModelOptionW4(key: "thinking", label: "Thinking", type: "select", choices: [
            .init(value: "off", label: "Off"), .init(value: "minimal", label: "Minimal"), .init(value: "low", label: "Low"),
            .init(value: "medium", label: "Medium"), .init(value: "high", label: "High"),
        ], defaultChoice: "medium")
    }
}

/// Bascule de visibilité d'un modèle dans le sélecteur du composer.
struct ModelPickerVisibilityButton: View {
    @Environment(\.colorScheme) private var scheme
    let model: String
    let hidden: Bool
    let onToggle: () -> Void
    var body: some View {
        Button(action: onToggle) {
            HStack(spacing: 4) {
                LucideIcon(name: hidden ? "eye-off" : "eye", size: 13)
                Text(hidden ? "Hidden from picker" : "Shown in picker").font(SFont.ui(12))
            }
            .foregroundStyle(hidden ? SettingsColors.muted(scheme) : SettingsColors.strong(scheme))
            .padding(.horizontal, 8).frame(height: 24).sField()
        }
        .buttonStyle(.plain)
        .accessibilityLabel(hidden ? "Show \(model) in picker" : "Hide \(model) from picker")
    }
}

/// « Edit name and options » d'un modèle personnalisé.
struct CustomModelOptionsSheet: View {
    @Environment(\.colorScheme) private var scheme
    let slug: String
    let builtIn: [ModelDescriptor]
    @State var meta: ProviderModelMetaW4
    let onSave: (ProviderModelMetaW4) -> Void
    let onClose: () -> Void
    @State private var name = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Edit name and options").font(SFont.ui(15, .semibold)).foregroundStyle(SettingsColors.strong(scheme))
            Text(slug).font(.system(size: 12, design: .monospaced)).foregroundStyle(SettingsColors.muted(scheme))
            VStack(alignment: .leading, spacing: 4) {
                Text("Display name").font(SFont.ui(12, .medium))
                STextField(placeholder: slug, text: $name, width: nil)
            }
            HStack {
                Text("Options shown in the composer").font(SFont.ui(12, .medium))
                Spacer()
                Menu {
                    let withOptions = builtIn.filter { !ProviderModelMetaStore.options(from: $0).isEmpty }
                    ForEach(withOptions) { m in
                        Button(m.label) { meta.options = ProviderModelMetaStore.options(from: m) }
                    }
                    if !withOptions.isEmpty { Divider() }
                    Button("Thinking levels") { meta.options.append(ProviderModelMetaStore.thinkingTemplate) }
                } label: {
                    SDropdownLabel(text: "Copy from…", width: 150)
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("Copy options from a built-in model")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach($meta.options) { $o in optionEditor($o) }
                }
            }
            .frame(maxHeight: 320)
            SButton("Custom option", systemImage: "plus") {
                meta.options.append(CustomModelOptionW4(choices: [.init()]))
            }
            if let error { Text(error).font(SFont.ui(12)).foregroundStyle(T3.removed) }
            HStack {
                Spacer()
                SButton("Cancel") { onClose() }
                SButton("Save", prominent: true) { save() }
            }
        }
        .padding(20).frame(width: 520)
        .onAppear { name = meta.name ?? "" }
    }

    private func optionEditor(_ o: Binding<CustomModelOptionW4>) -> some View {
        let position = (meta.options.firstIndex { $0.id == o.wrappedValue.id } ?? 0) + 1
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                STextField(placeholder: "Option label", text: o.label, width: 180).accessibilityLabel("Option label")
                SPicker(value: o.type, options: [("select", "Select"), ("boolean", "Toggle")], width: 110, label: "Option type")
                Spacer()
                SIconButton(icon: "trash-2", label: "Remove option \(position)") { meta.options.removeAll { $0.id == o.wrappedValue.id } }
            }
            if o.wrappedValue.type == "select" {
                ForEach(o.choices) { $c in
                    HStack(spacing: 6) {
                        STextField(placeholder: "Choice value", text: $c.value, width: 140, mono: true).accessibilityLabel("Choice value")
                        STextField(placeholder: "Choice label", text: $c.label, width: 160).accessibilityLabel("Choice label")
                        Button { o.wrappedValue.choices.removeAll { $0.id == c.id } } label: {
                            Image(systemName: o.wrappedValue.defaultChoice == c.value && !c.value.isEmpty ? "star.fill" : "minus.circle")
                        }
                        .buttonStyle(.plain).foregroundStyle(SettingsColors.muted(scheme))
                        .accessibilityLabel("Remove choice \(c.value)")
                    }
                }
                SSmallButton("Add choice", icon: "plus") { o.wrappedValue.choices.append(.init()) }
            }
        }
        .padding(10).frame(maxWidth: .infinity, alignment: .leading).sField()
    }

    private func save() {
        var m = meta
        for i in m.options.indices {
            m.options[i].choices = m.options[i].choices.filter { !$0.value.trimmingCharacters(in: .whitespaces).isEmpty }
            if m.options[i].key.isEmpty {
                m.options[i].key = m.options[i].label.lowercased().filter { $0.isLetter || $0.isNumber }
            }
        }
        if let e = ProviderModelMetaStore.validate(meta.options) { error = e; return }
        let n = name.trimmingCharacters(in: .whitespaces)
        m.name = n.isEmpty || n == slug ? nil : n
        onSave(m)
    }
}
