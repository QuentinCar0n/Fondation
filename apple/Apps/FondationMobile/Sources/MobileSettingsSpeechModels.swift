import SwiftUI
import FondationKit

// Modèles de transcription de l'environnement (T3 iOS VoiceModelSection.tsx, SettingsVoiceModelsRouteScreen.tsx).
// L'environnement annonce ses modèles sur GET /api/speech/models ({ models: [...] } au format T3, ou une
// liste de noms) et reçoit POST /api/speech/models/<id>/install | select | cancel.
// fondationd sert ce catalogue (speech_models.rs : téléchargement réel, annulation, choix du modèle actif).
// Un environnement sans ce service répond 404 : « Not available on this environment ». Le réglage de test
// `speech-models` (MSTest, Debug) simule encore un catalogue hors connexion.

struct MSSpeechModel: Identifiable, Equatable {
    let id: String
    let name: String
    let size: Int64
    var description: String?
    var language: String?
    /// available, downloading, verifying, installed
    var state: String
    var downloaded: Int64?
    var active: Bool

    var isDownloading: Bool { state == "downloading" || state == "verifying" }
    var percent: Int { size > 0 ? Int((Double(downloaded ?? 0) / Double(size) * 100).rounded()) : 0 }
}

enum MSBytes {
    static func format(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
}

@Observable
@MainActor
final class MSEnvSpeech {
    static let shared = MSEnvSpeech()
    enum Status: Equatable { case checking, unsupported(String), ready }

    var status: Status = .checking
    var models: [MSSpeechModel] = []
    var loading = true
    var failed = false
    var canManage = !MSTest.on("speech-unmanaged")
    var busy = false
    var requested: String?
    var error: String?
    @ObservationIgnored private var simulation: Task<Void, Never>?

    var downloading: Bool { models.contains { $0.isDownloading } }
    var active: MSSpeechModel? { models.first { $0.active && $0.state == "installed" } }
    var pending: MSSpeechModel? { models.first { $0.isDownloading || requested == $0.id } }
    private var simulated: Bool { MSTest.on("speech-models") || MSTest.on("speech-fail") || MSTest.on("speech-empty") }

    func load(_ store: FondationStoreViewModel) async {
        if models.isEmpty { loading = true }
        // T3 voice.canManage : la connexion doit avoir la portée providers:manage.
        await MobileThreadB2Scopes.shared.load(store.baseURL)
        canManage = !MSTest.on("speech-unmanaged") && MobileThreadB2Scopes.shared.has("providers:manage")
        defer { loading = false }
        if simulated {
            try? await Task.sleep(for: .milliseconds(400))
            if MSTest.on("speech-fail") { status = .ready; failed = true; models = []; return }
            status = .ready
            failed = false
            if MSTest.on("speech-empty") { models = []; return }
            if models.isEmpty { models = Self.catalog }
            return
        }
        guard store.isConnected else { status = .unsupported("Not available on this environment"); return }
        var req = URLRequest(url: store.baseURL.appendingPathComponent("api/speech/models"))
        req.timeoutInterval = 10
        guard let (data, resp) = try? await URLSession.shared.data(for: req), let http = resp as? HTTPURLResponse else {
            status = .ready; failed = true; return
        }
        if http.statusCode == 404 { status = .unsupported("Not available on this environment"); return }
        guard http.statusCode == 200, let json = try? JSONSerialization.jsonObject(with: data) else { status = .ready; failed = true; return }
        let rows = (json as? [String: Any])?["models"] as? [[String: Any]] ?? (json as? [[String: Any]]) ?? []
        models = rows.compactMap { r in
            guard let id = (r["id"] as? String) ?? (r["name"] as? String) else { return nil }
            return MSSpeechModel(id: id, name: r["name"] as? String ?? id, size: (r["size"] as? NSNumber)?.int64Value ?? 0,
                                 description: Self.describe(r), language: r["language"] as? String,
                                 state: r["state"] as? String ?? "available", downloaded: (r["downloaded"] as? NSNumber)?.int64Value,
                                 active: r["active"] as? Bool ?? false)
        }
        status = .ready
        failed = false
        // Téléchargement en cours côté environnement : relecture toutes les 0,5 s pour la progression.
        if downloading, poller == nil {
            poller = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(500))
                guard let self else { return }
                self.poller = nil
                await self.load(store)
            }
        }
    }
    @ObservationIgnored private var poller: Task<Void, Never>?

    func download(_ m: MSSpeechModel, store: FondationStoreViewModel) {
        run("Could not download the model", id: m.id, store: store, action: "\(m.id)/install", failToken: "speech-download-fail") { [self] in
            guard let i = models.firstIndex(where: { $0.id == m.id }) else { return }
            models[i].state = "downloading"
            models[i].downloaded = 0
            simulation?.cancel()
            simulation = Task { [weak self] in
                // Avance simulée : 40 pas de 0,5 s, puis 2 s de vérification.
                for step in 1...40 {
                    try? await Task.sleep(for: .milliseconds(500))
                    guard let self, !Task.isCancelled, let j = self.models.firstIndex(where: { $0.id == m.id }), self.models[j].state == "downloading" else { return }
                    self.models[j].downloaded = m.size * Int64(step) / 40
                }
                guard let self, let j = self.models.firstIndex(where: { $0.id == m.id }) else { return }
                self.models[j].state = "verifying"
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let k = self.models.firstIndex(where: { $0.id == m.id }), self.models[k].state == "verifying" else { return }
                for n in self.models.indices { self.models[n].active = false }
                self.models[k].state = "installed"
                self.models[k].active = true
                self.models[k].downloaded = nil
            }
        }
    }

    /// Description avec vitesse et qualité FR / EN quand l'environnement les donne.
    static func describe(_ r: [String: Any]) -> String? {
        let base = r["description"] as? String
        var parts: [String] = []
        if let s = r["speed"] as? String, !s.isEmpty { parts.append(s) }
        if let fr = r["qualityFr"] as? String, !fr.isEmpty, fr != "None" { parts.append("FR \(fr.lowercased())") }
        if let en = r["qualityEn"] as? String, !en.isEmpty { parts.append("EN \(en.lowercased())") }
        guard !parts.isEmpty else { return base }
        return [base, parts.joined(separator: " \u{00B7} ")].compactMap { $0 }.joined(separator: "\n")
    }

    /// Supprime un modèle installé sur l'environnement (DELETE /api/speech/models/<id>).
    func remove(_ m: MSSpeechModel, store: FondationStoreViewModel) {
        guard !busy, !simulated else { return }
        busy = true
        Task {
            defer { busy = false }
            var req = URLRequest(url: store.baseURL.appendingPathComponent("api/speech/models/\(m.id)"))
            req.httpMethod = "DELETE"
            req.timeoutInterval = 15
            let ok = ((try? await URLSession.shared.data(for: req))?.1 as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } ?? false
            if !ok { error = "Could not delete the model" }
            await load(store)
        }
    }

    func select(_ m: MSSpeechModel, store: FondationStoreViewModel) {
        guard !m.active else { return }
        run("Could not select the model", id: nil, store: store, action: "\(m.id)/select", failToken: "speech-select-fail") { [self] in
            for n in models.indices { models[n].active = models[n].id == m.id }
        }
    }

    func cancel(_ m: MSSpeechModel, store: FondationStoreViewModel) {
        run("Could not cancel the download", id: nil, store: store, action: "\(m.id)/cancel", failToken: "speech-cancel-fail") { [self] in
            simulation?.cancel()
            if let i = models.firstIndex(where: { $0.id == m.id }) { models[i].state = "available"; models[i].downloaded = nil }
        }
    }

    private func run(_ failure: String, id: String?, store: FondationStoreViewModel, action: String, failToken: String, simulate: @escaping () -> Void) {
        guard !busy else { return }
        busy = true
        requested = id
        Task {
            defer { busy = false; requested = nil }
            if simulated {
                try? await Task.sleep(for: .milliseconds(300))
                if MSTest.on(failToken) { error = failure; return }
                simulate()
                return
            }
            let path = "api/speech/models/\(action)"
            var req = URLRequest(url: store.baseURL.appendingPathComponent(path))
            req.httpMethod = "POST"
            req.timeoutInterval = 15
            let ok = ((try? await URLSession.shared.data(for: req))?.1 as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } ?? false
            if !ok { error = failure; return }
            await load(store)
        }
    }

    /// Catalogue simulé (noms et tailles des modèles Whisper que T3 propose).
    static let catalog: [MSSpeechModel] = [
        MSSpeechModel(id: "whisper-base-en", name: "Whisper Base (English)", size: 147_951_465, description: "Fast, English only", language: "en", state: "available", active: false),
        MSSpeechModel(id: "whisper-small", name: "Whisper Small", size: 487_601_967, description: "Multilingual", language: nil, state: "available", active: false),
        MSSpeechModel(id: "whisper-large-v3-turbo", name: "Whisper Large v3 Turbo", size: 1_624_555_275, description: "Most accurate, multilingual", language: nil, state: "available", active: false),
    ]

    /// Modèle conseillé pour la langue de l'appareil (chooseSetupSpeechModel, simplifié).
    func recommended(language: String) -> MSSpeechModel? {
        models.first { $0.language == language && $0.state != "installed" } ?? models.first { $0.language == nil && $0.state != "installed" }
    }
}

/// Glyphe « téléchargé » de T3 (DownloadedGlyph).
private struct MSDownloadedGlyph: View {
    var body: some View {
        Image(systemName: "tray.and.arrow.down").font(.system(size: 20)).foregroundStyle(T3M.fg)
            .overlay(alignment: .bottomTrailing) {
                Image(systemName: "checkmark").font(.system(size: 7, weight: .bold)).foregroundStyle(.white)
                    .frame(width: 13, height: 13).background(T3M.primary, in: Circle()).offset(x: 5, y: 4)
            }
            .frame(width: 24, height: 24)
    }
}

/// Une rangée de modèle (VoiceModelRow) : installé (choix), en cours (annuler + barre), disponible (télécharger).
struct MSVoiceModelRow: View {
    @Bindable var store: FondationStoreViewModel
    let model: MSSpeechModel
    @Bindable var voice: MSEnvSpeech
    let separated: Bool
    var onDownload: (MSSpeechModel) -> Void

    var body: some View {
        VStack(spacing: 0) {
            if separated { MSSeparator() }
            if model.state == "installed" {
                Button { voice.select(model, store: store) } label: {
                    HStack(spacing: 12) {
                        MSDownloadedGlyph()
                        texts(model.description)
                        if model.active { Image(systemName: "checkmark").font(.system(size: 16, weight: .semibold)).foregroundStyle(T3M.primary) }
                    }
                    .padding(.horizontal, 16).padding(.vertical, 12).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!voice.canManage || voice.busy || voice.downloading)
                .accessibilityAddTraits(model.active ? [.isButton, .isSelected] : .isButton)
                .contextMenu {
                    Button("Delete \(model.name)", systemImage: "trash", role: .destructive) { voice.remove(model, store: store) }
                }
                .accessibilityAction(named: "Delete \(model.name)") { voice.remove(model, store: store) }
            } else if model.isDownloading || voice.requested == model.id {
                Button { voice.cancel(model, store: store) } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "xmark").font(.system(size: 17)).frame(width: 24, height: 24)
                        texts(model.state == "verifying" ? "Verifying download…" : "\(model.percent)% downloaded · Tap to cancel")
                    }
                    .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 6).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!voice.canManage || voice.busy)
                Group {
                    if model.state == "verifying" { ProgressView().progressViewStyle(.linear) } else {
                        ProgressView(value: Double(model.percent), total: 100)
                    }
                }
                .tint(T3M.primary)
                .padding(.horizontal, 16).padding(.bottom, 12)
                .accessibilityLabel("\(model.name) download progress")
                .accessibilityValue(model.state == "verifying" ? "Verifying" : "\(model.percent)%")
            } else {
                Button { onDownload(model) } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "tray.and.arrow.down").font(.system(size: 18)).frame(width: 24, height: 24)
                        texts(model.description, meta: MSBytes.format(model.size))
                    }
                    .padding(.horizontal, 16).padding(.vertical, 12).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!voice.canManage || voice.busy || voice.downloading)
            }
        }
        .foregroundStyle(T3M.fg)
    }

    private func texts(_ description: String?, meta: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(model.name).font(MSType.body).lineLimit(1)
            if let description { Text(description).font(MSType.footnote).foregroundStyle(T3M.muted) }
            if let meta { Text(meta).font(MSType.footnote).foregroundStyle(T3M.muted).monospacedDigit() }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// État du modèle local sous « Transcribe on » (EnvironmentVoiceStatus de T3).
struct MSEnvironmentVoiceStatus: View {
    @Bindable var store: FondationStoreViewModel
    @State private var voice = MSEnvSpeech.shared
    @State private var confirm: MSSpeechModel?

    var body: some View {
        Group {
            switch voice.status {
            case .checking: MSRowLayout(label: "Local model", description: "Checking…").accessibilityElement(children: .combine)
            case .unsupported(let reason): MSRowLayout(label: "Local model", description: reason).accessibilityElement(children: .combine)
            case .ready:
                if let p = voice.pending {
                    MSVoiceModelRow(store: store, model: p, voice: voice, separated: false) { confirm = $0 }
                } else if let a = voice.active {
                    MSLinkRow(label: a.name, value: "Ready") { MobileSettingsVoiceModels(store: store) }
                } else if !voice.canManage {
                    MSRowLayout(label: "Local model", detail: "No model installed").accessibilityElement(children: .combine)
                } else if let r = voice.recommended(language: Locale.current.language.languageCode?.identifier ?? "en") {
                    let size = MSBytes.format(r.size)
                    MSActionRow(icon: "tray.and.arrow.down", label: "Download \(r.name)",
                                description: r.language.map { "Recommended for \(Locale.current.localizedString(forLanguageCode: $0) ?? $0) · \(size)" } ?? size,
                                disabled: voice.busy || voice.downloading, chevron: false) { confirm = r }
                } else {
                    MSLinkRow(label: "Local model", value: "No model installed") { MobileSettingsVoiceModels(store: store) }
                }
            }
        }
        .msSpeechDownloadAlerts(store: store, voice: voice, confirm: $confirm)
        .task { if voice.status == .checking || voice.models.isEmpty { await voice.load(store) } }
    }
}

/// Choix « Local model » de l'environnement (LocalModelChoice de T3), ouvre la liste des modèles.
struct MSLocalModelChoice: View {
    @Bindable var store: FondationStoreViewModel
    let selected: Bool
    let onSelect: () -> Void
    @State private var voice = MSEnvSpeech.shared
    @State private var open = false

    var body: some View {
        Group {
            switch voice.status {
            case .checking: MSChoice(label: "Local model", description: "Checking…", selected: selected, disabled: true) {}
            case .unsupported(let reason): MSChoice(label: "Local model", description: reason, selected: selected, disabled: true) {}
            case .ready:
                let description: String = {
                    if let p = voice.models.first(where: { $0.isDownloading }) {
                        return p.state == "verifying" ? "Verifying \(p.name)…" : "Downloading \(p.name) · \(p.percent)%"
                    }
                    if let a = voice.active { return "Local model · \(MSBytes.format(a.size))" }
                    return "No model installed"
                }()
                MSChoice(label: voice.active?.name ?? "Local model", description: description, selected: selected) {
                    if !selected { onSelect() }
                    if selected || voice.active == nil { open = true }
                }
            }
        }
        .navigationDestination(isPresented: $open) { MobileSettingsVoiceModels(store: store) }
        .task { if voice.status == .checking { await voice.load(store) } }
    }
}

extension View {
    /// Confirmation « Download <model>? » et alerte d'échec T3, partagées par les rangées de modèles.
    func msSpeechDownloadAlerts(store: FondationStoreViewModel, voice: MSEnvSpeech, confirm: Binding<MSSpeechModel?>) -> some View {
        let host = msHostLabel(store)
        return self
            .alert("Download \(confirm.wrappedValue?.name ?? "")?", isPresented: Binding(get: { confirm.wrappedValue != nil }, set: { if !$0 { confirm.wrappedValue = nil } })) {
                Button("Cancel", role: .cancel) {}
                Button("Download") { if let m = confirm.wrappedValue { voice.download(m, store: store) } }
            } message: { Text("\(host) will download \(MSBytes.format(confirm.wrappedValue?.size ?? 0)) and use it as its transcription model.") }
            .alert(voice.error ?? "", isPresented: Binding(get: { voice.error != nil }, set: { if !$0 { voice.error = nil } })) {
                Button("OK", role: .cancel) {}
            }
    }
}
