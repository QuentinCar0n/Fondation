import SwiftUI
import AVFoundation
import Speech
import FondationKit

// Voix iOS, sur le modèle de T3 iOS : SettingsVoiceRouteScreen.tsx, SettingsVoiceModelsRouteScreen.tsx,
// VoiceModelSection.tsx, CloudVoiceSection.tsx, ReadAloudSection.tsx.
// Sur l'appareil : Speech (SFSpeechRecognizer, reconnaissance locale) et AVSpeechSynthesizer.
// Sur l'environnement : fondationd n'a pas de serveur de parole ; la page interroge
// /api/speech/models et affiche les états T3 d'échec (« Transcription unavailable »,
// « didn’t return its model list »). Les clés cloud sont enregistrées sur l'environnement
// (KV "secrets.speech.<fournisseur>") ; aucun appel à un service payant n'est fait d'ici.

/// Fournisseurs cloud T3 (CLOUD_SPEECH_PROVIDER_NAMES).
enum MSCloudSpeech {
    static let providers: [(id: String, label: String, company: String)] = [
        ("openai", "OpenAI", "OpenAI"), ("grok", "Grok Voice", "xAI"), ("openrouter", "OpenRouter", "OpenRouter"),
        ("elevenlabs", "ElevenLabs", "ElevenLabs"), ("deepgram", "Deepgram", "Deepgram"),
    ]
    static func keyName(_ id: String) -> String { "secrets.speech.\(id)" }
}

/// Réponse de l'environnement pour ses modèles de transcription.
enum MSSpeechModels: Equatable {
    case loading, unavailable, failed, ready([String])

    @MainActor
    static func fetch(_ store: FondationStoreViewModel) async -> MSSpeechModels {
        if MSTest.on("speech-models") { return .ready(MSEnvSpeech.catalog.map(\.name)) }
        if MSTest.on("speech-empty") { return .ready([]) }
        if MSTest.on("cloud-models-fail") || MSTest.on("speech-fail") { return .failed }
        var req = URLRequest(url: store.baseURL.appendingPathComponent("api/speech/models"))
        req.timeoutInterval = 10
        guard let (data, resp) = try? await URLSession.shared.data(for: req), let http = resp as? HTTPURLResponse else { return .failed }
        if http.statusCode == 404 { return .unavailable }
        guard http.statusCode == 200, let json = try? JSONSerialization.jsonObject(with: data) else { return .failed }
        let list = (json as? [String: Any])?["models"] as? [[String: Any]] ?? (json as? [[String: Any]]) ?? []
        return .ready(list.compactMap { $0["name"] as? String })
    }
}

struct MobileSettingsVoice: View {
    @Bindable var store: FondationStoreViewModel
    @AppStorage("fondation.mobile.dictation") private var dictation = true
    @AppStorage("fondation.mobile.transcribeOn") private var transcribeOn = "device"
    @AppStorage("fondation.mobile.voiceGrantedEnv") private var grantedEnv = ""
    @AppStorage("fondation.mobile.forgottenMics") private var forgottenRaw = ""
    @AppStorage("pref.readAloud.provider") private var readAloudProvider = "system"
    @UIModeSetting private var uiMode
    @State private var permission = AVAudioApplication.shared.recordPermission
    @State private var consent = false
    @State private var envState: MSSpeechModels = .loading
    @State private var inputs: [AVAudioSessionPortDescription] = []

    private var onDeviceReady: Bool {
        SFSpeechRecognizer(locale: Locale.current)?.supportsOnDeviceRecognition ?? false
    }
    private var host: String { msHostLabel(store) }

    var body: some View {
        MSPage(spacing: 21) {
            MSSection { MSSwitch(label: "Enable dictation", isOn: $dictation) }
            if dictation {
                // Plan, 3.3 : Dictation (accès micro) et Read aloud en mode simple ; moteur, modèles,
                // micros et réglages de lecture en mode avancé, sur cette même page.
                if uiMode == .advanced {
                    MobileDictationSettings(store: store)
                    W4RawAudioSection() // [w4] T3 « Raw audio »
                }
                MSSection("Microphone access", footer: permission == .denied
                          ? "Turn on microphone access for Fondation in Settings to use voice input."
                          : nil) {
                    switch permission {
                    case .granted: MSRowLayout(icon: "mic", label: "Microphone access", detail: "Allowed")
                    case .denied:
                        MSActionRow(icon: "gear", label: "Open Settings", chevron: false) {
                            if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) }
                        }
                    default:
                        MSActionRow(icon: "mic", label: "Allow microphone access", chevron: false) {
                            AVAudioApplication.requestRecordPermission { _ in
                                Task { @MainActor in permission = AVAudioApplication.shared.recordPermission }
                            }
                        }
                    }
                }
            }
            if uiMode == .advanced {
                MobileSettingsVoiceAdvanced(store: store, embedded: true)
            } else {
                MSSection {
                    MSSwitch(icon: "speaker.wave.2", label: "Read aloud", hint: "Play replies with the system voice.",
                             isOn: Binding(get: { readAloudProvider != "off" },
                                           set: { readAloudProvider = $0 ? (readAloudProvider == "off" ? "system" : readAloudProvider) : "off" }))
                }
            }
        }
        .msPageChrome("Voice")
        .alert("Send microphone audio to \(host)?", isPresented: $consent) {
            Button("Cancel", role: .cancel) {}
            Button("Use environment") { grantedEnv = host; transcribeOn = "environment" }
        } message: { Text("Finished recordings will be sent to \(host) for transcription. You can switch back to This device at any time.") }
        .task { envState = await MSSpeechModels.fetch(store) }
    }

    private var envDescription: String {
        if !store.isConnected { return "Not connected" }
        switch envState {
        case .loading: return "Checking…"
        case .unavailable, .failed: return "Transcription unavailable"
        case .ready: return "Send finished recordings to this environment."
        }
    }
}

/// Réglages avancés de la voix : environnement (modèles, cloud), micros, lecture à voix haute.
/// `embedded` : affichés dans la page Voice en mode avancé (plus de sous-page « Advanced »).
struct MobileSettingsVoiceAdvanced: View {
    @Bindable var store: FondationStoreViewModel
    var embedded = false
    @AppStorage("fondation.mobile.cloudVoice") private var cloudChoice = ""
    @AppStorage("fondation.mobile.micOrder") private var micOrderRaw = ""
    @AppStorage("fondation.mobile.transcribeOn") private var transcribeOn = "device"
    @AppStorage("fondation.mobile.forgottenMics") private var forgottenRaw = ""
    @State private var inputs: [AVAudioSessionPortDescription] = []

    var body: some View {
        let forgotten = Set(forgottenRaw.split(separator: "\u{1}").map(String.init))
        let order = micOrderRaw.split(separator: "\u{1}").map(String.init)
        // « Other » se trie comme les micros nommés (T3 : liste ordonnée, le premier connecté gagne).
        // Réglage de test `mic-extra` : un micro Bluetooth nommé, pour capturer « Forget <micro> » sur simulateur.
        let extra: [(String, String, Bool)] = MSTest.on("mic-extra") && !forgotten.contains("Test Headset") ? [("Test Headset", "Bluetooth", true)] : []
        let named = (inputs.filter { !forgotten.contains($0.portName) }.map { ($0.portName, kind($0.portType), $0.portType != .builtInMic) } + extra + [("Other", "Wired or Bluetooth", false)])
            .enumerated().sorted { (order.firstIndex(of: $0.element.0) ?? Int.max, $0.offset) < (order.firstIndex(of: $1.element.0) ?? Int.max, $1.offset) }.map(\.element)
        let rows = named
        let content = VStack(alignment: .leading, spacing: 21) {
            if transcribeOn != "device" {
                MSSection("Models") {
                    MSLocalModelChoice(store: store, selected: cloudChoice.isEmpty) { cloudChoice = "" }
                }
                MSSection("Cloud provider") {
                    MSLinkRow(icon: "cloud", label: "Cloud provider", value: cloudChoice.isEmpty ? nil : MSCloudSpeech.providers.first { $0.id == cloudChoice }?.label) { MobileSettingsCloudVoice(store: store) }
                }
            }
            MSSection("Microphones", footer: "Voice input uses the first connected one.",
                      info: "Voice input uses the first connected microphone in this list. A wired or Bluetooth microphone is added by name the first time you dictate with it connected; until then it falls under Other. Swipe left on a named microphone to forget it.") {
                ForEach(Array(rows.enumerated()), id: \.offset) { i, r in
                    VStack(spacing: 0) {
                        if i > 0 { MSSeparator(icon: true) }
                        MSRowLayout(icon: r.0 == "Other" ? "headphones" : "mic", label: r.0, detail: r.1) {
                            if r.2 {
                                Button { forgottenRaw = (forgotten.union([r.0])).sorted().joined(separator: "\u{1}") } label: {
                                    Image(systemName: "minus.circle").foregroundStyle(T3M.danger)
                                }
                                .buttonStyle(.plain).accessibilityLabel("Forget \(r.0)")
                            }
                            // Poignée de tri (SettingsDragHandle de T3) : Move up / Move down.
                            Menu {
                                if i > 0 { Button("Move up") { move(named.map(\.0), i, by: -1) } }
                                if i < named.count - 1 { Button("Move down") { move(named.map(\.0), i, by: 1) } }
                            } label: {
                                Image(systemName: "line.3.horizontal").foregroundStyle(T3M.muted).frame(width: 48, height: 44)
                            }
                            .disabled(named.count < 2)
                            .accessibilityLabel("Reorder \(r.0)")
                        }
                        .accessibilityElement(children: .contain)
                        .accessibilityLabel("\(r.0), \(r.1), \(i + 1) of \(rows.count)")
                    }
                }
            }
            MobileSettingsReadAloudSection(store: store)
        }
        Group {
            if embedded { content } else { MSPage(spacing: 21) { content }.msPageChrome("Voice") }
        }
        .task { inputs = await Task.detached(priority: .utility) { AVAudioSession.sharedInstance().availableInputs ?? [] }.value }
    }

    private func move(_ names: [String], _ i: Int, by d: Int) {
        var list = names
        let j = i + d
        guard list.indices.contains(i), list.indices.contains(j) else { return }
        list.swapAt(i, j)
        micOrderRaw = list.joined(separator: "\u{1}")
    }

    private func kind(_ t: AVAudioSession.Port) -> String {
        switch t {
        case .builtInMic: return "Built-in"
        case .bluetoothHFP, .bluetoothLE: return "Bluetooth"
        case .headsetMic: return "Headset"
        case .usbAudio: return "USB"
        case .carAudio: return "Car"
        default: return "External"
        }
    }
}

/// « Transcription models » (SettingsVoiceModelsRouteScreen + VoiceModelSection) : liste des modèles
/// de l'environnement, téléchargement avec progression, choix du modèle installé.
struct MobileSettingsVoiceModels: View {
    @Bindable var store: FondationStoreViewModel
    @State private var voice = MSEnvSpeech.shared
    @State private var query = ""
    @State private var confirm: MSSpeechModel?

    var body: some View {
        let host = msHostLabel(store)
        let needle = query.trimmingCharacters(in: .whitespaces)
        let shown = voice.models.filter { needle.isEmpty || $0.name.localizedCaseInsensitiveContains(needle) || ($0.language.flatMap { Locale.current.localizedString(forLanguageCode: $0) } ?? "").localizedCaseInsensitiveContains(needle) }
        MSPage(spacing: 21) {
            switch voice.status {
            case .checking:
                ProgressView().frame(maxWidth: .infinity).padding(.vertical, 32)
            case .unsupported(let reason):
                MSSection(footer: "Add a model using Fondation on \(host).") { MSRowLayout(label: "Local model", description: reason).accessibilityElement(children: .combine) }
            case .ready:
                if voice.loading && voice.models.isEmpty {
                    ProgressView().frame(maxWidth: .infinity).padding(.vertical, 32)
                } else if voice.failed && voice.models.isEmpty {
                    empty("Couldn’t load transcription models", "\(host) didn’t return its model list.", action: "Try again")
                } else if shown.isEmpty {
                    empty(needle.isEmpty ? "No transcription models" : "No models match", needle.isEmpty ? "\(host) has no models to list." : "Try another name or language.")
                } else {
                    if !voice.canManage {
                        Text("This connection can’t change settings on \(host).").font(MSType.footnote).foregroundStyle(T3M.muted)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, MSMetrics.hig.textInset)
                    }
                    MSSection {
                        ForEach(Array(shown.enumerated()), id: \.element.id) { i, m in
                            MSVoiceModelRow(store: store, model: m, voice: voice, separated: i > 0) { confirm = $0 }
                        }
                    }
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(T3M.muted)
                TextField("Search models or languages", text: $query).accessibilityLabel("Search models or languages")
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(T3M.muted) }
                        .accessibilityLabel("Clear model search")
                }
            }
            .padding(.horizontal, 16).frame(height: 48).mobileGlassCapsule()
            .padding(.horizontal, 20).padding(.bottom, 8)
        }
        .msPageChrome("Transcription models")
        .msSpeechDownloadAlerts(store: store, voice: voice, confirm: $confirm)
        .task { await voice.load(store) }
    }

    private func empty(_ title: String, _ detail: String, action: String? = nil) -> some View {
        VStack(spacing: 8) {
            Text(title).font(.system(size: 17, weight: .semibold))
            Text(detail).font(MSType.footnote).foregroundStyle(T3M.muted).multilineTextAlignment(.center)
            if let action { MSTextButton(label: action) { Task { await voice.load(store) } } }
        }
        .frame(maxWidth: .infinity).padding(.horizontal, 24).padding(.vertical, 40)
    }
}

/// « Cloud providers » (CloudVoiceSection) : liste, puis détail avec clé de l'environnement.
struct MobileSettingsCloudVoice: View {
    @Bindable var store: FondationStoreViewModel
    @AppStorage("fondation.mobile.cloudVoice") private var chosen = ""
    @State private var saved: [String: Bool] = [:]
    @State private var loading = true
    @State private var failed = false
    /// Fournisseurs que l'environnement ne connaît pas (clé non annoncée) : « Update the environment… ».
    private var unsupportedIds: Set<String> { MSTest.on("cloud-key-unsupported") ? ["deepgram"] : [] }

    var body: some View {
        MSPage(spacing: 21) {
            MSSection("Cloud providers", footer: store.isConnected ? "Audio goes through \(msHostLabel(store))." : nil) {
                if !store.isConnected {
                    MSRowLayout(icon: "bolt.horizontal.circle", label: "Environment not connected")
                } else if loading {
                    MSRowLayout(label: "Checking API keys…")
                } else if failed {
                    MSActionRow(label: "Could not load keys · Retry", chevron: false) { Task { await load() } }
                }
                ForEach(Array(MSCloudSpeech.providers.enumerated()), id: \.element.id) { i, p in
                    let unsupported = unsupportedIds.contains(p.id)
                    MSLinkRow(label: p.label, value: chosen == p.id ? "In use" : nil,
                              description: unsupported ? "Update the environment to use this provider"
                                : saved[p.id] == true || chosen == p.id ? nil
                                : MobileThreadB2Scopes.shared.has("providers:manage") ? "No API key"
                                : "No API key · Ask an administrator",
                              separated: i > 0 || !store.isConnected || loading || failed, disabled: !store.isConnected || unsupported || failed || loading) {
                        MobileSettingsCloudVoiceProvider(store: store, id: p.id, label: p.label, company: p.company, hasKey: saved[p.id] == true) { saved[p.id] = $0 }
                    }
                }
            }
        }
        .msPageChrome("Cloud provider")
        .task { await MobileThreadB2Scopes.shared.load(store.baseURL); await load() }
    }

    private func load() async {
        loading = true
        if MSTest.on("cloud-keys-fail") {
            try? await Task.sleep(for: .milliseconds(300))
            failed = true
            loading = false
            return
        }
        var map: [String: Bool] = [:]
        for p in MSCloudSpeech.providers {
            let (code, d) = await store.fetchKVStatus(MSCloudSpeech.keyName(p.id))
            // Clé absente : 404. Tout autre échec (réseau, erreur du démon) : « Could not load keys · Retry ».
            if code != 404 && !(200..<300).contains(code) { failed = true; loading = false; return }
            if (200..<300).contains(code), let s = try? JSONDecoder().decode(String.self, from: d) { map[p.id] = !s.isEmpty }
        }
        saved = map
        failed = false
        loading = false
    }
}

struct MobileSettingsCloudVoiceProvider: View {
    @Bindable var store: FondationStoreViewModel
    let id: String
    let label: String
    let company: String
    let hasKey: Bool
    let onSaved: (Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @AppStorage("fondation.mobile.cloudVoice") private var chosen = ""
    @State private var key = ""
    @State private var confirmUse = false
    @State private var confirmRemove = false
    @State private var error: String?
    @State private var models: MSSpeechModels = .loading
    @State private var query = ""
    @State private var showAll = false
    /// Modèle choisi sur cet appareil (T3 : le choix du modèle ne vaut que pour l'appareil).
    @AppStorage("fondation.mobile.cloudVoiceModel") private var modelChoices = ""
    private var model: String {
        get { (try? JSONDecoder().decode([String: String].self, from: Data(modelChoices.utf8)))?[id] ?? "" }
        nonmutating set {
            var all = (try? JSONDecoder().decode([String: String].self, from: Data(modelChoices.utf8))) ?? [:]
            all[id] = newValue
            modelChoices = (try? JSONEncoder().encode(all)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        }
    }

    var body: some View {
        let host = msHostLabel(store)
        MSPage(spacing: 21) {
            MSSection(label, footer: hasKey ? "The model choice applies only to this device." : "Add an API key to use this provider.") {
                if id == "openrouter" {
                    // T3 OpenRouterSignIn : connexion OpenRouter puis « or paste an API key ».
                    MSOpenRouterSignIn { k in key = k; await saveKey() }
                    MSSeparator()
                }
                if !hasKey && !MobileThreadB2Scopes.shared.has("providers:manage") {
                    MSRowLayout(label: "Ask an administrator to add an \(company) key").accessibilityElement(children: .combine)
                    MSSeparator()
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text("API key").font(MSType.footnoteMedium).foregroundStyle(T3M.muted)
                    SecureField(hasKey ? "Saved key · enter a new one to replace" : "\(label) API key", text: $key)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .accessibilityLabel("\(label) API key")
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
                MSSeparator()
                MSActionRow(label: chosen == id ? "Save" : hasKey && key.isEmpty ? "Use \(label)" : hasKey ? "Save key" : "Save and enable", disabled: !store.isConnected || (!hasKey && key.trimmingCharacters(in: .whitespaces).isEmpty), chevron: false) {
                    if !key.isEmpty && key.trimmingCharacters(in: .whitespaces).count < 8 { error = "Enter a valid API key."; return }
                    if chosen == id || !key.isEmpty && hasKey { Task { await saveKey() } } else { confirmUse = true }
                }
                if hasKey {
                    MSActionRow(label: "Remove key from environment", separated: true, danger: true, chevron: false) { confirmRemove = true }
                }
            }
            if chosen == id {
                MSSection("Model") {
                    switch models {
                    case .loading: MSRowLayout(label: "Loading transcription models…")
                    case .unavailable, .failed: MSActionRow(label: "Could not load models · Retry", chevron: false) { Task { models = await MSSpeechModels.fetch(store) } }
                    case .ready(let all):
                        let shown = all.filter { query.isEmpty || $0.localizedCaseInsensitiveContains(query) }
                        TextField("Search transcription models", text: $query).padding(.horizontal, 16).frame(minHeight: MSMetrics.hig.minRow)
                            .accessibilityLabel(id == "openrouter" ? "Search OpenRouter models" : "Search transcription models")
                        if shown.isEmpty { MSRowLayout(label: "No transcription model matches.") }
                        if !model.isEmpty && !all.contains(model) {
                            MSRowLayout(label: "\(label) no longer lists \(model). Dictation stays off until you choose another model.")
                                .accessibilityElement(children: .combine)
                        }
                        ForEach(showAll ? shown : Array(shown.prefix(6)), id: \.self) { m in
                            Button { model = m } label: {
                                HStack {
                                    Text(m).font(.system(size: 16)).foregroundStyle(T3M.fg)
                                    Spacer()
                                    if model == m { Image(systemName: "checkmark").foregroundStyle(T3M.primary) }
                                }
                                .padding(.horizontal, 16).frame(minHeight: MSMetrics.hig.minRow).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(model == m ? [.isButton, .isSelected] : .isButton)
                        }
                        if !showAll && shown.count > 6 {
                            MSActionRow(label: "Show all \(shown.count) models", separated: true, chevron: false) { showAll = true }
                        }
                    }
                }
            }
            MSTextButton(label: "Back to providers") { dismiss() }
        }
        .msPageChrome(label)
        .alert("Use \(label) for dictation?", isPresented: $confirmUse) {
            Button("Cancel", role: .cancel) {}
            Button("Use \(label)") { Task { if await saveKey() { chosen = id } } }
        } message: { Text("Audio is sent through \(host) using its API key. Select This device to stop sharing.") }
        .alert("Remove the \(label) key from \(host)?", isPresented: $confirmRemove) {
            Button("Cancel", role: .cancel) {}
            Button("Remove key", role: .destructive) {
                Task {
                    let ok = MSTest.on("cloud-save-fail") ? false : await store.putKV(MSCloudSpeech.keyName(id), json: Data("\"\"".utf8))
                    if ok { onSaved(false); if chosen == id { chosen = "" } } else { error = "Could not update the API key" }
                }
            }
        } message: { Text("Everyone using it for dictation will lose access.") }
        .alert(error ?? "", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) { Button("OK", role: .cancel) {} } message: {
            Text("Check the environment connection and your settings permissions.")
        }
        .task { if chosen == id { models = await MSSpeechModels.fetch(store) } }
    }

    @discardableResult
    private func saveKey() async -> Bool {
        let v = key.trimmingCharacters(in: .whitespaces)
        guard !v.isEmpty else { return hasKey }
        if id == "openrouter" { MSKeychain.save(MSOpenRouter.keychainAccount, v) }
        let ok = MSTest.on("cloud-save-fail") ? false : await store.putKV(MSCloudSpeech.keyName(id), json: (try? JSONEncoder().encode(v)) ?? Data())
        if ok { key = ""; onSaved(true) } else { error = hasKey ? "Could not update the API key" : "Could not enable cloud dictation" }
        return ok
    }
}

/// Installation d'un modèle de lecture sur l'environnement (modèle local, word timing). L'environnement
/// annonce ces modèles dans son catalogue de lecture ; fondationd n'en a pas encore (sections masquées).
/// Les jetons de test `tts-local` et `tts-word-timing` simulent l'installation, sans réseau.
@Observable
@MainActor
final class MSSimInstall {
    let name: String
    let size: Int64
    var state = "available"   // available, downloading, verifying, installed
    var downloaded: Int64 = 0
    @ObservationIgnored private var task: Task<Void, Never>?

    init(name: String, size: Int64) { self.name = name; self.size = size }
    var downloading: Bool { state == "downloading" || state == "verifying" }
    var percent: Int { size > 0 ? Int((Double(downloaded) / Double(size) * 100).rounded()) : 0 }
    var megabytes: Int { Int((Double(size) / 1024 / 1024).rounded()) }

    func download() {
        state = "downloading"; downloaded = 0
        task?.cancel()
        task = Task { [weak self] in
            for step in 1...30 {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, !Task.isCancelled, self.state == "downloading" else { return }
                self.downloaded = self.size * Int64(step) / 30
            }
            guard let self else { return }
            self.state = "verifying"
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled, self.state == "verifying" { self.state = "installed" }
        }
    }
    func cancel() { task?.cancel(); state = "available"; downloaded = 0 }
    func remove() { state = "available"; downloaded = 0 }

    static let localVoice = MSSimInstall(name: "Kokoro 82M", size: 345_000_000)
    static let wordTiming = MSSimInstall(name: "Word timing", size: 94_000_000)
}

/// « Read aloud » (ReadAloudSection.tsx) : fournisseur, voix, vitesse, arrière-plan, code, aperçu,
/// modèle local, word timing et clé d'API partagée avec la dictée.
struct MobileSettingsReadAloudSection: View {
    @Bindable var store: FondationStoreViewModel
    @AppStorage("pref.readAloud.provider") private var provider = "system"
    @AppStorage("pref.readAloud.voice") private var voiceId = ""
    @AppStorage("pref.readAloud.speed") private var speed = 1.0
    @AppStorage("pref.readAloud.background") private var background = false
    @AppStorage("pref.readAloud.skipCode") private var skipCode = true
    @State private var speaker = AVSpeechSynthesizer()
    @State private var playing = false
    @State private var local = MSSimInstall.localVoice
    @State private var timing = MSSimInstall.wordTiming
    @State private var key = ""
    @State private var keySaved: Bool?
    @State private var confirmRemove = false
    @State private var error = ""

    private var cloud: Bool { provider != "system" && provider != "local" && provider != "off" }
    private var company: String { MSCloudSpeech.providers.first { $0.id == provider }?.company ?? provider }

    var body: some View {
        let host = msHostLabel(store)
        let voiceName = AVSpeechSynthesisVoice(identifier: voiceId)?.name ?? "Default"
        VStack(alignment: .leading, spacing: 21) {
            VStack(alignment: .leading, spacing: 12) {
                MSSection("Read aloud") {
                    MSLinkRow(icon: "waveform", label: "Speech provider", value: provider == "system" ? "System voices" : provider == "local" ? (store.isConnected ? host : "Unavailable environment") : "\(MSCloudSpeech.providers.first { $0.id == provider }?.label ?? provider) via \(host)") {
                        MobileSettingsSpeechProviderPage(store: store, provider: $provider)
                    }
                    if provider == "system" {
                        MSLinkRow(icon: "person.wave.2", label: "Voice", value: voiceName, separated: true) { MobileSettingsVoicePicker(voiceId: $voiceId) }
                    } else {
                        MSLinkRow(icon: "cube", label: "Model", value: provider == "local" && local.state == "installed" ? local.name : "Choose a model", separated: true) { MobileSettingsCloudVoice(store: store) }
                    }
                    MSLinkRow(icon: "speedometer", label: "Speed", value: MSReadAloud.label(speed), separated: true) {
                        MSPage { MSSection { MSChoiceGroup(options: MSReadAloud.speeds.map { ($0, MSReadAloud.label($0), nil) }, selection: speed) { speed = $0; VoiceController.active?.speed = $0 } } }
                            .msPageChrome("Speed")
                    }
                    MSSwitch(icon: "speaker.wave.2", label: "Background playback", isOn: Binding(get: { background }, set: { v in
                        background = v
                        try? AVAudioSession.sharedInstance().setCategory(v ? .playback : .ambient, mode: .spokenAudio)
                    }), separated: true)
                    MSSwitch(icon: "chevron.left.forwardslash.chevron.right", label: "Skip code blocks", isOn: $skipCode, separated: true)
                    MSActionRow(icon: playing ? "stop.fill" : "play.fill", label: playing ? "Stop preview" : "Play preview", separated: true, chevron: false) { preview() }
                }
                if cloud && keySaved == false {
                    Text("\(host) has no \(company) API key. Add one under Speech API key.")
                        .font(MSType.footnote).foregroundStyle(T3M.danger).padding(.horizontal, MSMetrics.hig.textInset)
                        .accessibilityAddTraits(.isStaticText)
                }
            }
            if provider == "local" && MSTest.on("tts-local") {
                MSSection("Local model", footer: "Runs on the selected environment.") {
                    if local.downloading {
                        MSActionRow(label: "Cancel \(local.name) download", value: local.state == "verifying" ? "Verifying…" : "\(local.percent)% downloaded", chevron: false) { local.cancel() }
                    } else if local.state == "installed" {
                        MSActionRow(label: "Remove \(local.name)", value: "Installed", danger: true, chevron: false) { local.remove() }
                    } else {
                        MSActionRow(label: "Download \(local.name)", value: "\(local.megabytes) MB", chevron: false) { local.download() }
                    }
                }
            }
            if MSTest.on("tts-word-timing") && provider != "off" {
                MSSection("Word timing", footer: "For non-commercial use only.",
                          info: "Follows each spoken word exactly and starts reading right at the word you pick. Without it, the highlight is estimated. The model is for non-commercial use only.") {
                    if timing.downloading {
                        MSActionRow(label: "Cancel word timing download", value: timing.state == "verifying" ? "Verifying…" : "\(timing.percent)% downloaded", chevron: false) { timing.cancel() }
                    } else if timing.state == "installed" {
                        MSActionRow(label: "Delete the word timing model", value: "Installed", danger: true, chevron: false) { timing.remove() }
                    } else {
                        MSActionRow(label: "Download the word timing model", value: "\(timing.megabytes) MB", chevron: false) { timing.download() }
                    }
                }
            }
            if cloud && store.isConnected {
                MSSection("Speech API key", footer: keySaved == true ? "Leave empty to keep the saved key." : nil) {
                    VStack(alignment: .leading, spacing: 12) {
                        SecureField("API key", text: $key)
                            .textInputAutocapitalization(.never).autocorrectionDisabled().textContentType(.none)
                            .padding(.horizontal, 12).frame(minHeight: 40)
                            .msInnerField()
                            .accessibilityLabel("Read-aloud API key")
                        Button("Save key") { Task { await saveKey(key.trimmingCharacters(in: .whitespaces)) } }
                            .buttonStyle(.bordered).controlSize(.small).disabled(key.trimmingCharacters(in: .whitespaces).isEmpty)
                        if keySaved == true {
                            Button("Remove shared API key") { confirmRemove = true }
                                .buttonStyle(.bordered).controlSize(.small)
                        }
                        if !error.isEmpty { Text(error).font(MSType.footnote).foregroundStyle(T3M.danger).accessibilityAddTraits(.isStaticText) }
                    }
                    .padding(MSMetrics.innerPad)
                }
            }
        }
        .alert("Remove the \(company) key?", isPresented: $confirmRemove) {
            Button("Cancel", role: .cancel) {}
            Button("Remove key", role: .destructive) { Task { await saveKey(nil) } }
        } message: { Text("Everyone using \(company) for dictation or read aloud on \(host) will lose access.") }
        .task(id: provider) { await loadKey() }
        .onDisappear { speaker.stopSpeaking(at: .immediate) }
    }

    private func loadKey() async {
        guard cloud else { keySaved = nil; return }
        if MSTest.on("tts-key-missing") { keySaved = false; return }
        if let d = await store.fetchKV(MSCloudSpeech.keyName(provider)), let s = try? JSONDecoder().decode(String.self, from: d) { keySaved = !s.isEmpty } else { keySaved = false }
    }

    /// Enregistre (ou retire avec nil) la clé partagée avec la dictée (KV "secrets.speech.<fournisseur>").
    private func saveKey(_ value: String?) async {
        error = ""
        let body = (try? JSONEncoder().encode(value ?? "")) ?? Data()
        let ok = MSTest.on("cloud-save-fail") ? false : await store.putKV(MSCloudSpeech.keyName(provider), json: body)
        if ok { key = ""; keySaved = value != nil } else { error = value == nil ? "Could not remove the API key." : "Could not save the API key." }
    }

    private func preview() {
        if playing { speaker.stopSpeaking(at: .immediate); playing = false; return }
        let u = AVSpeechUtterance(string: "This is Fondation. Your agent’s response is ready to read aloud.")
        u.rate = Float(AVSpeechUtteranceDefaultSpeechRate) * Float(speed)
        if let v = AVSpeechSynthesisVoice(identifier: voiceId) { u.voice = v }
        speaker.speak(u)
        playing = true
        Task { try? await Task.sleep(for: .seconds(5)); playing = false }
    }
}

/// « Speech provider » : System voices, On an environment, Cloud via l'environnement.
struct MobileSettingsSpeechProviderPage: View {
    @Bindable var store: FondationStoreViewModel
    @Binding var provider: String
    @State private var confirm: (String, String)?
    @State private var envState: MSSpeechModels = .loading

    var body: some View {
        let host = msHostLabel(store)
        MSPage(spacing: 21) {
            MSSection { MSChoice(label: "System voices", selected: provider == "system") { provider = "system" } }
            MSSection("On an environment") {
                MSChoice(label: host, description: envState == .loading ? "Checking…" : envState == .unavailable || envState == .failed ? "Could not load speech models" : nil,
                         selected: provider == "local", disabled: { if case .ready = envState { return false } else { return true } }()) { provider = "local" }
            }
            MSSection("Cloud via \(host)") {
                ForEach(Array(MSCloudSpeech.providers.filter { $0.id != "deepgram" }.enumerated()), id: \.element.id) { i, p in
                    MSChoice(label: p.label, selected: provider == p.id, separated: i > 0, disabled: !store.isConnected) { confirm = (p.id, p.label) }
                }
            }
        }
        .msPageChrome("Speech provider")
        .alert("Read replies aloud with \(confirm?.1 ?? "")?", isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } })) {
            Button("Cancel", role: .cancel) {}
            Button("Use \(confirm?.1 ?? "")") { if let c = confirm { provider = c.0 } }
        } message: {
            Text("Replies you play are sent to \(MSCloudSpeech.providers.first { $0.id == confirm?.0 }?.company ?? "") through \(host), which bills its API key. The key is shared with dictation.")
        }
        .task { envState = await MSSpeechModels.fetch(store) }
    }
}

/// « Voice » : voix système, recherche, « Default voice ».
struct MobileSettingsVoicePicker: View {
    @Binding var voiceId: String
    @State private var query = ""
    @State private var voices: [AVSpeechSynthesisVoice] = []

    var body: some View {
        let shown = voices.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || $0.language.localizedCaseInsensitiveContains(query) }
        ScrollView {
            LazyVStack(spacing: 0) {
                MSChoice(label: "Default", selected: voiceId.isEmpty) { voiceId = "" }
                ForEach(shown, id: \.identifier) { v in
                    MSChoice(label: v.name, description: Locale.current.localizedString(forIdentifier: v.language) ?? v.language, selected: voiceId == v.identifier, separated: true) { voiceId = v.identifier }
                }
                if shown.isEmpty && !query.isEmpty { MSNote("No voice matches.").padding(.vertical, 12) }
            }
            .msCard()
            .clipShape(RoundedRectangle(cornerRadius: MSMetrics.hig.radius, style: .continuous))
            .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 80)
        }
        .background(T3M.screen.ignoresSafeArea())
        .safeAreaInset(edge: .bottom) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(T3M.muted)
                TextField("Search voices", text: $query).accessibilityLabel("Search voices")
            }
            .padding(.horizontal, 16).frame(height: 48).mobileGlassCapsule()
            .padding(.horizontal, 20).padding(.bottom, 8)
        }
        .msPageChrome("Read-aloud voice")
        .task {
            let lang = Locale.current.language.languageCode?.identifier ?? "en"
            voices = await Task.detached(priority: .utility) {
                AVSpeechSynthesisVoice.speechVoices().sorted { ($0.language.hasPrefix(lang) ? 0 : 1, $0.name) < ($1.language.hasPrefix(lang) ? 0 : 1, $1.name) }
            }.value
        }
    }
}
