import SwiftUI
import AppKit
import Speech
import FondationKit

// Lignes Voice (_chat.settings.voice) qui n'apparaissent qu'avec un moteur choisi :
// Language (Apple Speech), Transcription models / Use existing / Streaming / Hardware / Unload (modèle local),
// Correction cue et Use a separate cleanup model (Cleanup activé).

enum VoicePrefs {
    static let language = "pref.voice.language"              // "auto" | identifiant de locale
    static let localModel = "pref.voice.localModel"          // id du modèle choisi ou chemin
    static let streaming = "pref.voice.streaming"
    static let hardware = "pref.voice.hardware"              // "auto" | "cpu" | "gpu"
    static let unloadAfter = "pref.voice.unloadAfter"        // minutes, 0 = Immediately
    static let correctionCue = "pref.voice.correctionCue"
    static let separateCleanupModel = "pref.voice.separateCleanupModel"
    static let cleanupModel = "pref.voice.cleanupModel"

    /// Locale de reconnaissance choisie (nil = Automatic, langue du Mac).
    static func recognizerLocale() -> Locale? {
        guard let id = UserDefaults.standard.string(forKey: language), id != "auto", !id.isEmpty else { return nil }
        return Locale(identifier: id)
    }

}

/// Ligne « Language » : Auto (français ou anglais), Français, English. Vaut pour tous les moteurs.
struct VoiceLanguageRow: View {
    @AppStorage(VoicePrefs.language) private var language = "auto"

    var body: some View {
        SRow("Language", info: "Auto recognizes French and English for each dictation. Right-click the microphone to switch while dictating.") {
            SPicker(value: $language, options: [("auto", "Auto (FR / EN)"), ("fr-FR", "Français"), ("en-US", "English")],
                    width: 200, label: "Transcription language")
        }
    }
}

/// Modèle Whisper du catalogue du démon (`GET /api/speech/models`).
struct DaemonSpeechModel: Identifiable, Equatable {
    let id: String
    let name: String
    let size: Int64
    let description: String
    let state: String
    let downloaded: Int64?
    let active: Bool
    let speed: String
    let qualityFr: String
    let qualityEn: String
    let recommended: Bool
    var linkedFrom: String? = nil
    var failed = false

    var progress: Double { size > 0 ? Double(downloaded ?? 0) / Double(size) : 0 }
}

/// Gestionnaire des modèles du démon : les mêmes fichiers servent au composer du Mac et à l'iPhone (moteur Mac).
@MainActor
@Observable
final class DaemonSpeechModels {
    var models: [DaemonSpeechModel] = []
    var failed = false
    var busy = false
    var status: EnvironmentVoiceStatus?
    @ObservationIgnored private var poller: Task<Void, Never>?

    func load(_ base: URL) async {
        var req = URLRequest(url: base.appendingPathComponent("api/speech/models"))
        req.timeoutInterval = 10
        guard let (data, resp) = try? await DaemonClient.shared.data(for: req), (resp as? HTTPURLResponse)?.statusCode == 200,
              let rows = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["models"] as? [[String: Any]] else {
            failed = true
            return
        }
        failed = false
        models = rows.compactMap { r in
            guard let id = r["id"] as? String else { return nil }
            return DaemonSpeechModel(id: id, name: r["name"] as? String ?? id, size: (r["size"] as? NSNumber)?.int64Value ?? 0,
                                     description: r["description"] as? String ?? "", state: r["state"] as? String ?? "available",
                                     downloaded: (r["downloaded"] as? NSNumber)?.int64Value, active: r["active"] as? Bool ?? false,
                                     speed: r["speed"] as? String ?? "", qualityFr: r["qualityFr"] as? String ?? "",
                                     qualityEn: r["qualityEn"] as? String ?? "", recommended: r["recommended"] as? Bool ?? false,
                                     linkedFrom: r["linkedFrom"] as? String, failed: r["failed"] as? Bool ?? false)
        }
        status = await EnvironmentSpeechClient(baseURL: base).status(timeout: 5)
        if models.contains(where: { $0.state == "downloading" || $0.state == "verifying" }), poller == nil {
            poller = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(600))
                guard let self else { return }
                self.poller = nil
                await self.load(base)
            }
        }
    }

    @discardableResult
    func send(_ base: URL, _ method: String, _ path: String) async -> Bool {
        busy = true
        defer { busy = false }
        var req = URLRequest(url: base.appendingPathComponent("api/speech/models/\(path)"))
        req.httpMethod = method
        req.timeoutInterval = 15
        let resp = try? await DaemonClient.shared.data(for: req)
        await load(base)
        return (200..<300).contains((resp?.1 as? HTTPURLResponse)?.statusCode ?? 0)
    }
}

/// Lignes du modèle local : catalogue Whisper du démon (taille, vitesse, qualité FR / EN), téléchargement
/// avec progression, choix, suppression ; puis les réglages de streaming, matériel et déchargement.
struct VoiceLocalModelRows: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    @State private var catalog = DaemonSpeechModels()
    @AppStorage(VoicePrefs.streaming) private var streaming = true
    @AppStorage(VoicePrefs.hardware) private var hardware = "auto"
    @AppStorage(VoicePrefs.language) private var language = "auto"
    @State private var search = ""
    @State private var sort = "recommended"
    @State private var downloadedOnly = false
    @State private var cancelFailed = false

    private var models: [DaemonSpeechModel] {
        let q = search.lowercased()
        let rows = catalog.models.filter { (q.isEmpty || $0.name.lowercased().contains(q)) && (!downloadedOnly || $0.state == "installed") }
        return VoiceModelRanking.sort(rows, by: sort, language: language)
    }

    var body: some View {
        if !catalog.models.isEmpty {
            VoiceModelSetupCard(store: store, catalog: catalog, pick: VoiceModelRanking.recommended(catalog.models, language: language))
        }
        SStackRow("Transcription models", info: "Downloaded once on this Mac. Audio is transcribed on this Mac, also when you dictate from your iPhone with the Mac engine." + (streaming ? " Downloaded models show words live as you speak." : "")) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 6) {
                    VoiceModelSearchField(text: $search)
                    VoiceSortMenu(sort: $sort, downloadedOnly: $downloadedOnly)
                        .frame(width: 28, height: 28)
                }
                .padding(8)
                Rectangle().fill(SettingsColors.divider(scheme)).frame(height: 1)
                VStack(spacing: 0) {
                    if catalog.failed {
                        HStack {
                            Text("Fondation didn’t return its model list.").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                            Spacer()
                            SSmallButton("Retry loading models") { Task { await catalog.load(store.baseURL) } }
                        }
                        .padding(.horizontal, 12).frame(height: 52)
                    } else if models.isEmpty {
                        Text(catalog.models.isEmpty ? "Loading…" : "No transcription model matches.")
                            .font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 12).frame(height: 52)
                    }
                    ForEach(Array(models.enumerated()), id: \.element.id) { i, m in
                        if i > 0 { Rectangle().fill(SettingsColors.divider(scheme)).frame(height: 1).padding(.leading, 40) }
                        VoiceModelListRow(model: m, recommended: VoiceModelRanking.badge(m.id, language: language) == "Recommended",
                                          busy: catalog.busy,
                                          select: { Task { await catalog.send(store.baseURL, "POST", "\(m.id)/select") } },
                                          download: { Task { await catalog.send(store.baseURL, "POST", "\(m.id)/install") } },
                                          cancel: { Task { cancelFailed = !(await catalog.send(store.baseURL, "POST", "\(m.id)/cancel")) } },
                                          delete: { Task { await catalog.send(store.baseURL, "DELETE", m.id) } })
                    }
                }
            }
            .background(SettingsColors.field(scheme).opacity(scheme == .dark ? 0.4 : 1))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .sBorder(SettingsColors.cardBorder(scheme), radius: 10)
            VStack(alignment: .leading, spacing: 4) {
                if cancelFailed {
                    Text("Could not cancel the download").font(SFont.ui(12)).foregroundStyle(FStyle.hex(0xF87171))
                }
                if catalog.models.contains(where: \.failed) {
                    Text("Could not download the model. Check the environment’s connection and disk space.")
                        .font(SFont.ui(12)).foregroundStyle(FStyle.hex(0xF87171))
                }
                if catalog.status?.helper == false {
                    Text("This Fondation build has no speech helper. Update Fondation to transcribe with a local model.")
                        .font(SFont.ui(12)).foregroundStyle(FStyle.hex(0xF87171))
                }
            }
        }
        .task { await catalog.load(store.baseURL) }
        VoiceUseExistingRow(store: store, catalog: catalog)
        SRow("Streaming transcription", info: "Transcribe while recording. Turn off to transcribe after stopping, which may help when live transcription falls behind.") {
            SSwitch(isOn: $streaming, label: "Streaming transcription")
        }
        SRow("Hardware", info: "Auto uses the Mac’s GPU (Metal).") {
            SPicker(value: $hardware, options: [("auto", "Auto"), ("cpu", "CPU"), ("gpu", "Selected GPU")], width: 160, label: "Transcription hardware")
        }
        VoiceModelMemoryRows(store: store)
    }
}

/// Champ de recherche des modèles : loupe et champ nu dans le cadre des champs Settings (comme Keybindings).
struct VoiceModelSearchField: View {
    @Environment(\.colorScheme) private var scheme
    @Binding var text: String
    var body: some View {
        HStack(spacing: 6) {
            LucideIcon(name: "search", size: 14).foregroundStyle(SettingsColors.muted(scheme).opacity(0.8))
            TextField("", text: $text, prompt: Text("Search transcription models").foregroundColor(SettingsColors.muted(scheme).opacity(0.72)))
                .textFieldStyle(.plain)
                .font(SFont.ui(13))
                .foregroundStyle(SettingsColors.strong(scheme))
                .accessibilityLabel("Search transcription models")
            if !text.isEmpty {
                SIconButton(icon: "x", size: 18, iconSize: 12, label: "Clear search") { text = "" }
            }
        }
        .padding(.horizontal, 9)
        .frame(height: 28)
        .frame(maxWidth: .infinity)
        .sField()
    }
}

/// Ligne du catalogue : pastille de sélection, nom (un seul badge discret, Recommended), méta alignée
/// (taille, vitesse, qualité FR / EN en points) et colonne d'action de largeur fixe.
struct VoiceModelListRow: View {
    @Environment(\.colorScheme) private var scheme
    let model: DaemonSpeechModel
    var recommended = false
    var busy = false
    var select: () -> Void = {}
    var download: () -> Void = {}
    var cancel: () -> Void = {}
    var delete: () -> Void = {}
    @State private var hovering = false

    static let actionWidth: CGFloat = 112
    private var m: DaemonSpeechModel { model }
    private var installed: Bool { m.state == "installed" }
    private var selectable: Bool { installed && !m.active }
    private var accent: Color { SettingsColors.switchOn }

    var body: some View {
        HStack(spacing: 12) {
            indicator.frame(width: 16, height: 16)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(m.name).font(SFont.ui(13, .medium))
                        .foregroundStyle(SettingsColors.strong(scheme).opacity(installed || m.state == "missing" ? 1 : 0.85))
                        .lineLimit(1).truncationMode(.tail)
                    if recommended { VoiceBadge("Recommended") }
                }
                meta
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            action.frame(width: Self.actionWidth, alignment: .trailing)
        }
        .padding(.horizontal, 12)
        .frame(height: 52)
        .background(background)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture { if selectable && !busy { select() } }
        .contextMenu {
            if selectable { Button("Use model", action: select) }
            if installed || m.state == "missing" { Button("Delete \(m.name)", role: .destructive, action: delete) }
            if m.state == "available" { Button("Download \(m.name)", action: download) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(m.name)
        .accessibilityValue(m.active ? "Selected" : installed ? "Downloaded" : m.state == "missing" ? "Not found" : "")
        .accessibilityAddTraits(m.active ? .isSelected : [])
        .animation(.easeOut(duration: 0.12), value: hovering)
    }

    private var background: Color {
        if m.active { return FStyle.accentSoft(scheme).opacity(scheme == .dark ? 0.55 : 0.6) }
        if hovering { return SettingsColors.navSelected(scheme).opacity(0.6) }
        return .clear
    }

    @ViewBuilder private var indicator: some View {
        switch m.state {
        case "installed":
            if m.active {
                ZStack {
                    Circle().fill(accent)
                    Image(systemName: "checkmark").font(.system(size: 8, weight: .heavy)).foregroundStyle(FStyle.onAccent(scheme))
                }
            } else {
                Circle().strokeBorder(SettingsColors.muted(scheme).opacity(hovering ? 0.9 : 0.5), lineWidth: 1.5)
            }
        case "missing":
            SIcon.view("triangle-alert", size: 14).foregroundStyle(FStyle.hex(0xF59E0B))
        default:
            Circle().strokeBorder(SettingsColors.muted(scheme).opacity(0.22), style: StrokeStyle(lineWidth: 1.5, dash: [2, 2.5]))
        }
    }

    @ViewBuilder private var meta: some View {
        if let path = m.linkedFrom {
            Text(m.state == "missing" ? "Not found: \(path)" : path)
                .font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme))
                .lineLimit(1).truncationMode(.middle)
        } else {
            HStack(spacing: 12) {
                Text(ByteCountFormatter.string(fromByteCount: m.size, countStyle: .file))
                    .monospacedDigit().frame(width: 52, alignment: .leading)
                Text(m.state == "missing" ? "Not found" : m.speed).frame(width: 60, alignment: .leading)
                VoiceQualityDots(label: "FR", quality: m.qualityFr)
                VoiceQualityDots(label: "EN", quality: m.qualityEn)
            }
            .font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme))
            .lineLimit(1)
        }
    }

    @ViewBuilder private var action: some View {
        HStack(spacing: 4) {
            Group {
                switch m.state {
                case "downloading", "verifying":
                    let p = m.state == "verifying" ? 1 : m.progress
                    HStack(spacing: 6) {
                        VoiceProgressRing(progress: p).frame(width: 14, height: 14)
                        Text(m.state == "verifying" ? "Verifying" : "\(Int((p * 100).rounded())) %")
                            .font(SFont.ui(11)).monospacedDigit().foregroundStyle(SettingsColors.muted(scheme))
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Speech model download progress")
                    .accessibilityValue(m.state == "verifying" ? "Verifying" : "\(Int((p * 100).rounded())) percent")
                case "installed":
                    if m.active {
                        Text("In use").font(SFont.ui(12, .medium)).foregroundStyle(accent)
                    } else {
                        VoiceRowButton(title: "Use", action: select).accessibilityLabel("Use \(m.name)")
                    }
                case "missing":
                    Text("Not found").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                default:
                    VoiceRowButton(title: ByteCountFormatter.string(fromByteCount: m.size, countStyle: .file), icon: "download", action: download)
                        .accessibilityLabel("Download \(m.name)")
                        .disabled(busy)
                }
            }
            .frame(width: 84)
            Group {
                switch m.state {
                case "downloading", "verifying":
                    SIconButton(icon: "x", label: "Cancel download", action: cancel)
                case "missing":
                    SIconButton(icon: "trash-2", label: "Delete \(m.name)", action: delete)
                case "installed":
                    SIconButton(icon: "trash-2", label: "Delete \(m.name)", action: delete)
                        .opacity(hovering ? 1 : 0)
                        .allowsHitTesting(hovering)
                default:
                    Color.clear
                }
            }
            .frame(width: 24, height: 24)
        }
    }
}

/// Bouton de ligne à largeur fixe (cadre des petits boutons Settings) : toutes les actions s'alignent.
struct VoiceRowButton: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var enabled
    let title: String
    var icon: String? = nil
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let icon { SIcon.view(icon, size: 13).opacity(0.8) }
                Text(title).font(SFont.ui(12, .medium)).monospacedDigit()
            }
            .foregroundStyle(SettingsColors.strong(scheme).opacity(enabled ? 1 : 0.5))
            .frame(width: 84, height: 24)
            .sField(radius: 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Qualité FR / EN : libellé court et cinq points (None, Low, Fair, Good, Very good, Excellent).
struct VoiceQualityDots: View {
    @Environment(\.colorScheme) private var scheme
    let label: String
    let quality: String
    private var level: Int {
        ["none": 0, "low": 1, "fair": 2, "good": 3, "very good": 4, "excellent": 5][quality.lowercased()] ?? 0
    }
    var body: some View {
        HStack(spacing: 4) {
            Text(label)
            HStack(spacing: 2) {
                ForEach(0..<5, id: \.self) { i in
                    Circle().fill(SettingsColors.muted(scheme).opacity(i < level ? 0.9 : 0.25)).frame(width: 4, height: 4)
                }
            }
        }
        .opacity(quality.isEmpty ? 0 : 1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label == "FR" ? "French" : "English") quality: \(level == 0 ? "not supported" : quality.lowercased())")
        .help("\(label == "FR" ? "French" : "English"): \(level == 0 ? "not supported" : quality.lowercased())")
    }
}

/// Anneau de progression du téléchargement (accent sur piste atténuée).
struct VoiceProgressRing: View {
    @Environment(\.colorScheme) private var scheme
    let progress: Double
    var body: some View {
        ZStack {
            Circle().stroke(SettingsColors.muted(scheme).opacity(0.2), lineWidth: 2)
            Circle().trim(from: 0, to: max(0.02, min(progress, 1)))
                .stroke(SettingsColors.switchOn, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.linear(duration: 0.3), value: progress)
        }
    }
}

/// Lignes du moteur cloud : fournisseur, clé (coffre Fondation, partagé avec l'iPhone, ou trousseau du Mac), modèle.
struct VoiceCloudRows: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    @AppStorage(DictationPrefs.cloudProvider) private var provider = CloudSpeechProvider.openai.rawValue
    @AppStorage(DictationPrefs.cloudModel) private var model = ""
    @State private var key = ""
    @State private var status: EnvironmentVoiceStatus?
    @State private var local = false
    @State private var message: String?
    @State private var checked = false
    @State private var confirmRemove = false

    private var env: String { store.shell?.environment.name ?? Host.current().localizedName ?? "this Mac" }
    private var keyDetail: String {
        if let message { return message }
        if let saved { return saved }
        if !store.isConnected { return "Connect to \(env) with dictation access to continue." }
        if !checked { return "Checking for an API key…" }
        if status?.vault == false { return "Ask an administrator on \(env) to add an API key." }
        return "Not set."
    }

    private var p: CloudSpeechProvider { CloudSpeechProvider(rawValue: provider) ?? .openai }
    private var saved: String? {
        if local { return "Saved in this Mac’s Keychain" }
        if status?.cloud[p.rawValue] == true { return "Saved in the Fondation vault (also used by your iPhone)" }
        return nil
    }

    var body: some View {
        SRow("Provider", "Audio segments go to this provider with your API key.",
             info: "If it fails, dictation falls back to the local model, then Apple.") {
            SPicker(value: $provider, options: CloudSpeechProvider.allCases.map { ($0.rawValue, $0.label) }, width: 200, label: "Cloud transcription provider")
        }
        if p == .openrouter {
            VoiceOpenRouterRows(store: store, model: $model, hasKey: saved != nil) { Task { message = nil; await refresh() } }
        }
        SRow("API key", keyDetail, info: "Keys are never shown again or logged.") {
            HStack(spacing: 7) {
                SecureField("", text: $key, prompt: Text("Paste key").foregroundColor(SettingsColors.muted(scheme).opacity(0.72)))
                    .textFieldStyle(.plain).font(SFont.ui(13)).padding(.horizontal, 11).frame(width: 170, height: 28).sField()
                    .accessibilityLabel("API key")
                SButton("Save") { Task { await save(vault: true) } }.disabled(key.isEmpty)
                    .help("Save in the Fondation vault, shared with your iPhone")
                Menu {
                    Button("Save in this Mac’s Keychain only") { Task { await save(vault: false) } }.disabled(key.isEmpty)
                    Button("Remove key", role: .destructive) { confirmRemove = true }
                } label: { Image(systemName: "ellipsis") }
                .menuStyle(.borderlessButton).fixedSize()
                .accessibilityLabel("Manage key")
                .help("Manage key")
            }
        }
        .task(id: provider) { await refresh() }
        .confirmationDialog("Remove key", isPresented: $confirmRemove) {
            Button("Remove key", role: .destructive) { Task { await remove() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Everyone using \(p.label) for dictation or read aloud on \(env) will lose access.")
        }
        if p != .openrouter {
            SRow("Model") {
                STextField(placeholder: p.defaultModel, text: $model, width: 200, mono: true)
            }
        }
    }

    private func refresh() async {
        local = CloudSpeechKeychain.hasKey(p)
        status = await EnvironmentSpeechClient(baseURL: store.baseURL).status(timeout: 5)
        checked = true
    }

    private func save(vault: Bool) async {
        let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
        key = ""
        if vault {
            let ok = await EnvironmentSpeechClient(baseURL: store.baseURL).setVaultKey(value, for: p)
            message = ok ? "Saved in the Fondation vault (also used by your iPhone)" : "Couldn’t save this change. Check your connection and try again."
        } else {
            message = CloudSpeechKeychain.setKey(value, for: p) ? "Saved in this Mac’s Keychain" : "Couldn’t save the key."
        }
        await refresh()
    }

    private func remove() async {
        CloudSpeechKeychain.setKey(nil, for: p)
        _ = await EnvironmentSpeechClient(baseURL: store.baseURL).setVaultKey("", for: p)
        message = "Key removed."
        await refresh()
    }
}

/// « Test model » : dictée d'essai avec le moteur choisi (8 s au plus), puis texte, moteur, langue et latence.
struct TranscriptionTestRow: View {
    @Bindable var store: FondationStoreViewModel
    @State private var session = DictationSession()
    @State private var result = ""

    var body: some View {
        SRow("Test dictation", detail, info: "Say a sentence. Cleanup is skipped, so you see exactly what the model heard.") {
            HStack(spacing: 8) {
                if session.isRecording { DictationWaveform(levels: session.levels, color: FStyle.stop).frame(width: 22, height: 14) }
                SButton(session.isRecording ? "Stop" : session.isBusy ? "Transcribing…" : "Record a test", systemImage: session.isRecording ? "stop.fill" : "waveform") {
                    if session.isRecording { session.stop() } else { start() }
                }
                .disabled(session.isBusy)
            }
        }
    }

    private var detail: String {
        if session.isRecording { return session.text.isEmpty ? "Listening… Say a sentence with a few technical words." : session.text }
        if let e = session.error { return DictationController.shortLabel(e.rawValue) }
        guard !result.isEmpty else { return "" }
        var meta = [session.engine?.label ?? "Engine"]
        if let ms = session.lastLatencyMs { meta.append("\(ms) ms after you stopped") }
        if let l = session.detectedLanguage { meta.append(l.label) }
        if let n = session.notice { meta.append(n) }
        return "“\(result)”  \(meta.joined(separator: " · "))"
    }

    private func start() {
        result = ""
        session.start(settings: MacDictation.settings(), backends: DictationBackends(environment: EnvironmentSpeechClient(baseURL: store.baseURL), isMac: true)) { text, final in
            if final { result = text.isEmpty ? "No speech heard." : text }
        }
        Task { try? await Task.sleep(for: .seconds(8)); if session.isRecording { session.stop() } }
    }
}

/// Lignes de Cleanup visibles quand « Clean up transcripts » est activé.
struct VoiceCleanupExtraRows: View {
    @Bindable var store: FondationStoreViewModel
    @AppStorage(VoicePrefs.correctionCue) private var cue = ""
    @AppStorage(VoicePrefs.separateCleanupModel) private var separate = false
    @AppStorage(VoicePrefs.cleanupModel) private var model = ""

    var body: some View {
        SRow("Correction cue", info: "The phrase you say to fix a mistake, like “scratch that”.") {
            STextField(placeholder: "scratch that", text: $cue, width: 176).accessibilityLabel("Correction cue")
        }
        SRow("Use a separate cleanup model", info: "Model for transcript cleanup, such as a cheaper or faster one. When disabled, use the text generation model configured for this environment.") {
            HStack(spacing: 8) {
                if separate {
                    // « Cleanup model not saved » : un modèle d'un fournisseur indisponible n'est pas enregistré.
                    SModelPicker(store: store, value: Binding(get: { model }, set: { v in
                        let inst = String(v.split(separator: "/").first ?? "")
                        if let p = store.providers.first(where: { $0.instanceId == inst }), !p.available {
                            ToastCenter.shared.show(.error, "Cleanup model not saved", description: "\(p.label) is not available on this environment.")
                            return
                        }
                        model = v
                    }), width: 240, label: "Cleanup model")
                }
                SSwitch(isOn: $separate, label: "Use a separate cleanup model")
            }
        }
    }
}
