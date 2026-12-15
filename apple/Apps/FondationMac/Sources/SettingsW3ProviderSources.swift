import FondationKit
import SwiftUI

/// Réglages > Providers > Usage providers (T3 `UsageLimitSources`) : hubs CLIProxyAPI et sources
/// HTTP lus par le démon (`usage_limit_sources.rs`). La clé reste sur l'environnement.
struct UsageLimitSourcesSection: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel

    struct Source: Identifiable, Hashable { let id, kind, label, url: String; let enabled, hasKey: Bool }
    struct Snapshot { let error: String?; let accounts: [String]; let quotas: [String] }

    @State private var sources: [Source] = []
    @State private var snapshots: [String: Snapshot] = [:]
    @State private var adding: String?
    @State private var reading = false

    private var envName: String { store.shell?.environment.name ?? "This Mac" }

    var body: some View {
        SSection("Usage providers", accessory: {
            HStack(spacing: 8) {
                SSmallButton("Add hub", icon: "plus") { adding = "cliproxy" }
                SSmallButton("Add HTTP source", icon: "plus") { adding = "http" }
            }
        }) {
            if sources.isEmpty {
                SText(text: "No usage sources configured.", size: 14, weight: .medium, lineHeight: 20).foregroundStyle(SettingsColors.strong(scheme))
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.vertical, 12)
            }
            ForEach(sources) { s in
                SRow(s.label, detail(s)) {
                    HStack(spacing: 6) {
                        SSwitch(isOn: Binding(get: { s.enabled }, set: { on in Task { await setEnabled(s, on) } }), label: "Enable \(s.label)")
                        SIconButton(icon: "trash-2", label: "Remove \(s.label)") { Task { await remove(s) } }
                    }
                }
            }
        }
        .task { await load() }
        .sheet(item: Binding(get: { adding.map { AddKind(kind: $0) } }, set: { adding = $0?.kind })) { k in
            AddUsageLimitSourceSheet(store: store, kind: k.kind, environmentName: envName) {
                adding = nil
                Task { await load() }
            }
        }
    }

    private struct AddKind: Identifiable { let kind: String; var id: String { kind } }

    private func detail(_ s: Source) -> String {
        let head = s.kind == "http" ? "HTTP quota source" : "CLIProxyAPI hub"
        guard s.enabled else { return "\(head) · Off" }
        guard let snap = snapshots[s.id] else { return reading ? "\(head) · Reading" : head }
        if let e = snap.error { return "\(head) · \(e)" }
        let lines = s.kind == "http" ? snap.quotas : snap.accounts
        return lines.isEmpty ? "\(head) · No accounts" : "\(head) · " + lines.joined(separator: " · ")
    }

    private func load() async {
        let (code, data) = await W3HTTP.send(store.baseURL, "api/usage-limit-sources")
        guard code == 200 else { return }
        sources = (W3HTTP.object(data)["sources"] as? [[String: Any]] ?? []).map {
            Source(id: $0["id"] as? String ?? "", kind: $0["kind"] as? String ?? "cliproxy", label: $0["label"] as? String ?? "",
                   url: $0["url"] as? String ?? "", enabled: $0["enabled"] as? Bool ?? true, hasKey: $0["has_key"] as? Bool ?? false)
        }
        guard sources.contains(where: \.enabled) else { return }
        reading = true
        let (c2, d2) = await W3HTTP.send(store.baseURL, "api/usage-limit-sources/read", timeout: 40)
        reading = false
        guard c2 == 200 else { return }
        for s in W3HTTP.object(d2)["sources"] as? [[String: Any]] ?? [] {
            guard let id = s["id"] as? String else { continue }
            let accounts = (s["accounts"] as? [[String: Any]] ?? []).map { a in
                "\(a["provider"] as? String ?? "")\((a["email"] as? String).map { " \($0)" } ?? "")\(a["disabled"] as? Bool == true ? " (off)" : "")"
            }
            let quotas = (s["quotaAccounts"] as? [[String: Any]] ?? []).map { a in
                let w = (a["windows"] as? [[String: Any]] ?? []).map { "\($0["label"] as? String ?? "") \(Int(($0["usedPercent"] as? Double ?? 0).rounded()))%" }
                return "\(a["label"] as? String ?? "") \(w.joined(separator: ", "))"
            }
            snapshots[id] = Snapshot(error: s["error"] as? String, accounts: accounts, quotas: quotas)
        }
    }

    private func setEnabled(_ s: Source, _ on: Bool) async {
        _ = await W3HTTP.send(store.baseURL, "api/usage-limit-sources/\(s.id)", method: "PUT",
                              json: ["kind": s.kind, "url": s.url, "label": s.label, "enabled": on])
        await load()
    }

    private func remove(_ s: Source) async {
        _ = await W3HTTP.send(store.baseURL, "api/usage-limit-sources/\(s.id)", method: "DELETE")
        snapshots[s.id] = nil
        await load()
    }
}

/// « Add a CLIProxyAPI hub » / « Add an HTTP quota source » (T3 `AddUsageLimitSourceDialog`).
struct AddUsageLimitSourceSheet: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    let kind: String
    let environmentName: String
    let onClose: () -> Void
    @State private var url = ""
    @State private var key = ""
    @State private var keySecret: SecretRefW3?
    @State private var label = ""
    @State private var error: String?

    private var http: Bool { kind == "http" }
    private var canSave: Bool {
        let u = URL(string: url.trimmingCharacters(in: .whitespaces))
        let okURL = u.flatMap(\.scheme).map { ["http", "https"].contains($0) } ?? false
        return okURL && (http || !key.isEmpty || keySecret != nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(http ? "Add an HTTP quota source" : "Add a CLIProxyAPI hub").font(SFont.ui(15, .semibold))
                .foregroundStyle(SettingsColors.strong(scheme))
            SMuted(http ? "Read quotas from an endpoint on \(environmentName)."
                        : "Show the quota of every Codex, Claude, and Grok account the hub pools, next to the providers on \(environmentName). The key stays on that server.")
            field(http ? "Endpoint URL" : "Hub URL") { STextField(placeholder: "https://hub.example.ts.net:8318", text: $url, width: nil, mono: true) }
            field(http ? "Bearer token (optional)" : "Management key") {
                HStack(spacing: 6) {
                    ProviderSecretSource(secret: $keySecret, label: http ? "Bearer token (optional)" : "Management key", baseURL: store.baseURL) {}
                    if keySecret == nil {
                        SecureField("", text: $key).textFieldStyle(.roundedBorder)
                            .accessibilityLabel(http ? "Bearer token (optional)" : "Management key")
                    }
                }
            }
            field("Label (optional)") { STextField(placeholder: "Defaults to the hub's host name", text: $label, width: nil) }
            if let error { Text(error).font(SFont.ui(12)).foregroundStyle(T3.removed) }
            HStack {
                Spacer()
                SButton("Cancel") { onClose() }
                SButton(http ? "Add source" : "Add hub", prominent: true) { Task { await save() } }.disabled(!canSave)
            }
        }
        .padding(20).frame(width: 440)
    }

    private func field<C: View>(_ title: String, @ViewBuilder _ c: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 6) { Text(title).font(SFont.ui(12, .medium)); c() }
    }

    private func save() async {
        let u = url.trimmingCharacters(in: .whitespaces)
        let host = URL(string: u)?.host ?? "source"
        let id = (kind + "-" + host).map { $0.isLetter || $0.isNumber ? $0 : "-" }.reduce("") { $0 + String($1) }
        var body: [String: Any] = ["kind": kind, "url": u, "enabled": true]
        if !label.trimmingCharacters(in: .whitespaces).isEmpty { body["label"] = label.trimmingCharacters(in: .whitespaces) }
        if let s = keySecret { body["managementKey"] = ["provider": s.provider, "reference": s.reference] } else { body["managementKey"] = key }
        let (code, data) = await W3HTTP.send(store.baseURL, "api/usage-limit-sources/\(String(id.prefix(64)))", method: "PUT", json: body)
        if code == 200 { onClose() } else { error = code == 0 ? "Could not reach the server" : String(data: data, encoding: .utf8) }
    }
}

/// Réglages > Providers > Text generators (T3 `TextGeneratorsSettings`) : API compatibles OpenAI,
/// enregistrées dans le KV `textGenerators`. « Connect » et « Show models » listent les modèles
/// (`GET <base>/models`) via le démon, sans envoyer de prompt.
struct TextGeneratorsSection: View {
    @Bindable var store: FondationStoreViewModel

    struct Generator: Codable, Hashable, Identifiable {
        var id: String
        var name: String
        var baseUrl: String
        var apiKey: String = ""
        var enabled = true
    }

    @State private var generators: [Generator] = []
    @State private var adding = false
    @State private var showing: Generator?

    var body: some View {
        SSection("Text generators", accessory: {
            SSmallButton("Add generator", icon: "plus") { adding = true }
        }) {
            if generators.isEmpty { SRow("No text generators yet", "Add a model API to write thread titles, commit messages, and other short text without starting a coding agent.") }
            ForEach(generators) { g in
                SRow(g.enabled ? g.name : "\(g.name) · Disabled", g.baseUrl) {
                    HStack(spacing: 6) {
                        SButton("Show models") { showing = g }
                        SSwitch(isOn: Binding(get: { g.enabled }, set: { on in
                            if let i = generators.firstIndex(of: g) { generators[i].enabled = on; save() }
                        }), label: "Enable \(g.name)")
                        SIconButton(icon: "trash-2", label: "Remove \(g.name)") { generators.removeAll { $0.id == g.id }; save() }
                    }
                }
            }
        }
        .task {
            generators = MacKV.cached(store, "textGenerators", as: [Generator].self) ?? []
            if let r = await MacKV.read(store, "textGenerators", as: [Generator].self) { generators = r ?? [] }
        }
        .sheet(isPresented: $adding) {
            AddTextGeneratorSheet(store: store) { g in
                if let g { generators.append(g); save() }
                adding = false
            }
        }
        .sheet(item: $showing) { g in TextGeneratorModelsSheet(store: store, generator: g) { showing = nil } }
    }

    private func save() { MacKV.write(store, "textGenerators", generators) }

    static func models(_ store: FondationStoreViewModel, baseUrl: String, apiKey: String) async -> Result<[String], TextGeneratorError> {
        let (code, data) = await W3HTTP.send(store.baseURL, "api/text-generators/models", method: "POST",
                                             json: ["baseUrl": baseUrl, "apiKey": apiKey], timeout: 30)
        guard code == 200 else { return .failure(TextGeneratorError(message: "Could not reach the server")) }
        let o = W3HTTP.object(data)
        if let e = o["error"] as? String { return .failure(TextGeneratorError(message: e)) }
        return .success(o["models"] as? [String] ?? [])
    }
}


struct TextGeneratorError: Error { let message: String }

struct AddTextGeneratorSheet: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    let onDone: (TextGeneratorsSection.Generator?) -> Void

    private static let presets: [(id: String, label: String, url: String)] = [
        ("openai", "OpenAI", "https://api.openai.com/v1"),
        ("openrouter", "OpenRouter", "https://openrouter.ai/api/v1"),
        ("anthropic", "Anthropic", "https://api.anthropic.com/v1"),
        ("custom", "Custom", ""),
    ]
    @State private var preset = "openai"
    @State private var baseUrl = "https://api.openai.com/v1"
    @State private var key = ""
    @State private var name = ""
    @State private var checking = false
    @State private var error: String?
    @State private var connected: (TextGeneratorsSection.Generator, Int)?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Add a text generator").font(SFont.ui(15, .semibold)).foregroundStyle(SettingsColors.strong(scheme))
            SMuted("Writes thread titles, commit messages, and other short text without starting a coding agent. Your API key is stored on this environment.")
            if let (g, count) = connected {
                SMuted("\(g.name) is connected and lists \(count) models. Switch any of these to it, or keep what they use now.")
                HStack { Spacer(); SButton("Done", prominent: true) { onDone(g) } }
            } else {
                Text("Service").font(SFont.ui(12, .medium))
                Picker("Service", selection: $preset) {
                    ForEach(Self.presets, id: \.id) { Text($0.label).tag($0.id) }
                }
                .pickerStyle(.segmented).labelsHidden()
                .onChange(of: preset) { _, p in baseUrl = Self.presets.first { $0.id == p }?.url ?? ""; error = nil }
                if preset == "custom" {
                    Text("Base URL").font(SFont.ui(12, .medium))
                    STextField(placeholder: "http://localhost:11434/v1", text: $baseUrl, width: nil, mono: true)
                }
                Text(preset == "custom" ? "API key (optional)" : "API key").font(SFont.ui(12, .medium))
                SecureField("", text: $key).textFieldStyle(.roundedBorder).accessibilityLabel("API key")
                Text("Name (optional)").font(SFont.ui(12, .medium))
                STextField(placeholder: preset == "custom" ? "e.g. My local model" : Self.presets.first { $0.id == preset }?.label ?? "", text: $name, width: nil)
                if let error { Text(error).font(SFont.ui(12)).foregroundStyle(T3.removed) }
                HStack {
                    Spacer()
                    SButton("Cancel") { onDone(nil) }
                    SButton(checking ? "Connecting" : "Connect", prominent: true) { Task { await connect() } }
                        .disabled(checking || baseUrl.isEmpty || (preset != "custom" && key.isEmpty))
                }
            }
        }
        .padding(20).frame(width: 480)
    }

    private func connect() async {
        checking = true
        defer { checking = false }
        switch await TextGeneratorsSection.models(store, baseUrl: baseUrl, apiKey: key) {
        case .failure(let e): error = e.message
        case .success(let m):
            let label = name.trimmingCharacters(in: .whitespaces).isEmpty
                ? (preset == "custom" ? (URL(string: baseUrl)?.host ?? baseUrl) : Self.presets.first { $0.id == preset }?.label ?? baseUrl)
                : name.trimmingCharacters(in: .whitespaces)
            connected = (TextGeneratorsSection.Generator(id: UUID().uuidString, name: label, baseUrl: baseUrl, apiKey: key), m.count)
        }
    }
}

struct TextGeneratorModelsSheet: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    let generator: TextGeneratorsSection.Generator
    let onClose: () -> Void
    @State private var models: [String]?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("\(generator.name) models").font(SFont.ui(15, .semibold)).foregroundStyle(SettingsColors.strong(scheme))
            SMuted(models == nil ? (error != nil ? "The model list couldn't load." : "Loading the model list.")
                                 : "\(models?.count ?? 0) models available. Pick one in a text generation model picker.")
            if let error { Text(error).font(SFont.ui(12)).foregroundStyle(T3.removed) }
            if let models {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(models, id: \.self) { Text($0).font(.system(size: 12, design: .monospaced)) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 280)
                .accessibilityLabel("Models")
            } else if error == nil { ProgressView().controlSize(.small) }
            HStack { Spacer(); SButton("Refresh") { Task { await load() } }; SButton("Done", prominent: true) { onClose() } }
        }
        .padding(20).frame(width: 420)
        .task { await load() }
    }

    private func load() async {
        models = nil
        error = nil
        switch await TextGeneratorsSection.models(store, baseUrl: generator.baseUrl, apiKey: generator.apiKey) {
        case .success(let m): models = m
        case .failure(let e): error = e.message
        }
    }
}
