import SwiftUI
import FondationKit

// Settings > Voice, partie dictée : moteur (Apple sur l'iPhone, Mac, cloud), langue, vocabulaire,
// remplissage, modèles Apple FR / EN, et essai avec transcription et latence. Moteurs et replis :
// FondationSpeech (DictationSession). Clés cloud : trousseau de l'iPhone ou coffre du Mac, jamais affichées.

struct MobileDictationSettings: View {
    @Bindable var store: FondationStoreViewModel
    @AppStorage(DictationPrefs.engine) private var engine = DictationEngineKind.apple.rawValue
    @AppStorage(DictationPrefs.language) private var language = DictationLanguage.auto.rawValue
    @AppStorage(DictationPrefs.vocabulary) private var vocabulary = ""
    @AppStorage(DictationPrefs.removeFillers) private var removeFillers = false
    @AppStorage(DictationPrefs.cloudProvider) private var provider = CloudSpeechProvider.openai.rawValue
    @AppStorage(DictationPrefs.cloudModel) private var cloudModel = ""
    @AppStorage(DictationPrefs.macEngine) private var macEngine = "whisper"
    @AppStorage("fondation.mobile.voiceGrantedEnv") private var grantedEnv = ""
    @State private var status: EnvironmentVoiceStatus?
    @State private var assets: [DictationLanguage: AppleSpeech.AssetState] = [:]
    @State private var installing: [DictationLanguage: Double] = [:]
    @State private var deviceKeys: Set<String> = []
    @State private var keyDraft = ""
    @State private var keySaving = false
    @State private var keyMessage: String?
    @State private var consent = false

    private var host: String { msHostLabel(store) }
    private var kind: DictationEngineKind { DictationEngineKind(rawValue: engine) ?? .apple }
    private var cloud: CloudSpeechProvider { CloudSpeechProvider(rawValue: provider) ?? .openai }

    var body: some View {
        Group {
            MSSection("Transcribe with", info: "Falls back to Apple on this iPhone when offline.") {
                MSChoice(label: "Apple on this iPhone", hint: "On device, works offline. Live text while you speak.", selected: kind == .apple) { select(.apple) }
                MSChoice(label: "Mac (\(host))", description: macDescription, selected: kind == .mac, separated: true, disabled: !store.isConnected) {
                    if grantedEnv == host { select(.mac) } else { consent = true }
                }
                MSChoice(label: "Cloud provider", description: cloudDescription, selected: kind == .cloud, separated: true) { select(.cloud) }
            }
            // L'environnement autorisé pour la dictée n'est plus appairé sur cet appareil.
            if kind == .mac && !grantedEnv.isEmpty && grantedEnv != host
                && !MobileEnvironmentStore.shared.saved.contains(where: { $0.label == grantedEnv }) {
                MSSection {
                    MSRowLayout(icon: "desktopcomputer", label: "Previously selected environment", description: "No longer paired")
                        .accessibilityElement(children: .combine)
                }
            }
            if kind == .mac { macSection }
            if kind == .cloud { cloudSection }
            MSSection("Language", info: "Auto recognizes French and English.") {
                MSChoiceGroup(options: DictationLanguage.allCases.map { ($0.rawValue, $0.label, nil as String?) }, selection: language) { language = $0 }
            }
            appleModelsSection
            MSSection("Vocabulary", info: "Names and code terms, separated by commas.") {
                TextField("SwiftUI, Fondation, cargo test", text: $vocabulary, axis: .vertical)
                    .lineLimit(2...5)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(.horizontal, 16).padding(.vertical, 12)
                    .frame(minHeight: MSMetrics.hig.minRow)
                    .accessibilityLabel("Dictation vocabulary")
                    .accessibilityHint("Engines use them as hints and the transcript keeps their spelling.")
            }
            MSSection {
                MSSwitch(label: "Remove filler words", hint: "Drops hesitations like euh and um. Punctuation and capitals are always added.", isOn: $removeFillers)
            }
            MobileDictationTestSection(store: store)
        }
        .alert("Send microphone audio to \(host)?", isPresented: $consent) {
            Button("Cancel", role: .cancel) {}
            Button("Use \(host)") { grantedEnv = host; select(.mac) }
        } message: { Text("Recordings are sent to \(host) in short segments and transcribed there. You can switch back to This iPhone at any time.") }
        .task { await refresh() }
    }

    private func select(_ k: DictationEngineKind) {
        engine = k.rawValue
    }

    private var macDescription: String {
        guard store.isConnected else { return "Not connected" }
        guard let s = status else { return "Checking\u{2026}" }
        if !s.helper { return "Update needed" }
        if let name = s.whisper.modelName { return name }
        return s.apple.available ? "Apple" : "No transcription model"
    }

    private var cloudDescription: String {
        let where_ = deviceKeys.contains(cloud.rawValue) ? "key on this iPhone" : status?.cloud[cloud.rawValue] == true ? "key on \(host)" : "add an API key"
        return "\(cloud.label), \(where_)"
    }

    private var macSection: some View {
        MSSection("Engine on \(host)") {
            MSChoice(label: "Local model (Whisper)", description: status?.whisper.modelName ?? "No model downloaded", selected: macEngine == "whisper") { macEngine = "whisper" }
            MSChoice(label: "Apple on the Mac", description: status?.apple.available == true ? nil : "Unavailable", selected: macEngine == "apple", separated: true) { macEngine = "apple" }
            MSLinkRow(icon: "square.stack.3d.down.right", label: "Models", hint: "Download, choose or delete Whisper models", separated: true) { MobileSettingsVoiceModels(store: store) }
        }
    }

    private var cloudSection: some View {
        VStack(spacing: 21) {
            MSSection("Provider") {
                ForEach(Array(CloudSpeechProvider.allCases.enumerated()), id: \.element) { i, p in
                    let onDevice = deviceKeys.contains(p.rawValue), onMac = status?.cloud[p.rawValue] == true
                    MSChoice(label: p.label, description: onDevice ? "Key saved on this iPhone" : onMac ? "Key saved on \(host)" : "No API key",
                             selected: cloud == p, separated: i > 0) { provider = p.rawValue; keyDraft = ""; keyMessage = nil }
                }
            }
            MSSection("API key", footer: keyMessage ?? "Stored in the Keychain.",
                      info: "Keys never leave the Keychain except to call \(cloud.label). Saving on \(host) stores the key in the Fondation vault and sends audio through the Mac.") {
                VStack(alignment: .leading, spacing: 10) {
                    SecureField(deviceKeys.contains(cloud.rawValue) || status?.cloud[cloud.rawValue] == true ? "Replace the saved key" : "Paste your \(cloud.label) key", text: $keyDraft)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .padding(.horizontal, 12).frame(minHeight: 44)
                        .msInnerField()
                        .accessibilityLabel("API key")
                    HStack(spacing: 10) {
                        Button("Save on this iPhone") { saveDevice() }.buttonStyle(.bordered).disabled(keyDraft.isEmpty)
                        Button("Save on \(host)") { Task { await saveVault() } }.buttonStyle(.bordered)
                            .disabled(keyDraft.isEmpty || !store.isConnected || keySaving)
                    }
                    if deviceKeys.contains(cloud.rawValue) || status?.cloud[cloud.rawValue] == true {
                        Button("Remove saved key", role: .destructive) { Task { await removeKeys() } }.textFont(MSType.footnote)
                    }
                    TextField("Model (default \(cloud.defaultModel))", text: $cloudModel)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .padding(.horizontal, 12).frame(minHeight: 40)
                        .msInnerField()
                        .accessibilityLabel("Cloud model")
                }
                .padding(MSMetrics.innerPad)
            }
        }
    }

    private var appleModelsSection: some View {
        MSSection("Apple models on this iPhone", info: "Download once, then works offline.") {
            ForEach(Array([DictationLanguage.fr, .en].enumerated()), id: \.element) { i, l in
                VStack(spacing: 0) {
                    if i > 0 { MSSeparator() }
                    MSRowLayout(label: l.label, detail: installing[l] == nil && assets[l] != .downloadable ? assetLabel(l) : nil) {
                        if let p = installing[l] {
                            ProgressView(value: p).frame(width: 70).accessibilityLabel("Downloading \(l.label)")
                        } else if assets[l] == .downloadable {
                            Button("Download") { install(l) }.buttonStyle(.bordered).accessibilityLabel("Download \(l.label) model")
                        }
                    }
                }
            }
        }
    }

    private func assetLabel(_ l: DictationLanguage) -> String {
        switch assets[l] {
        case .installed: "Ready"
        case .downloadable: "Not downloaded"
        case .unsupported: "Unavailable"
        case nil: "Checking\u{2026}"
        }
    }

    private func install(_ l: DictationLanguage) {
        installing[l] = 0
        Task {
            try? await AppleSpeech.install(l) { p in Task { @MainActor in if installing[l] != nil { installing[l] = p } } }
            installing[l] = nil
            assets[l] = await AppleSpeech.assetState(l)
        }
    }

    private func refresh() async {
        deviceKeys = Set(CloudSpeechProvider.allCases.filter(CloudSpeechKeychain.hasKey).map(\.rawValue))
        for l in [DictationLanguage.fr, .en] { assets[l] = await AppleSpeech.assetState(l) }
        if store.isConnected { status = await EnvironmentSpeechClient(baseURL: store.baseURL).status(timeout: 5) }
    }

    private func saveDevice() {
        let ok = CloudSpeechKeychain.setKey(keyDraft.trimmingCharacters(in: .whitespacesAndNewlines), for: cloud)
        keyDraft = ""
        keyMessage = ok ? "Saved in this iPhone's Keychain." : "Couldn't save the key."
        Task { await refresh() }
    }

    private func saveVault() async {
        keySaving = true
        let ok = await EnvironmentSpeechClient(baseURL: store.baseURL).setVaultKey(keyDraft.trimmingCharacters(in: .whitespacesAndNewlines), for: cloud)
        keySaving = false
        keyDraft = ""
        keyMessage = ok ? "Saved in the Fondation vault on \(host)." : "\(host) couldn't save the key."
        await refresh()
    }

    private func removeKeys() async {
        CloudSpeechKeychain.setKey(nil, for: cloud)
        if status?.cloud[cloud.rawValue] == true { _ = await EnvironmentSpeechClient(baseURL: store.baseURL).setVaultKey("", for: cloud) }
        keyMessage = "Key removed."
        await refresh()
    }
}

/// Essai : enregistre jusqu'à 8 s avec le moteur choisi, puis montre le texte, le moteur et la latence.
struct MobileDictationTestSection: View {
    @Bindable var store: FondationStoreViewModel
    @State private var session = DictationSession()
    @State private var result = ""
    @State private var stopper: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: FMetrics.headerSpacing + 1) {
            MSSection("Test dictation") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 12) {
                        Button {
                            if session.isRecording { session.stop() } else { start() }
                        } label: {
                            Label(session.isRecording ? "Stop" : session.isBusy ? "Transcribing\u{2026}" : "Record a test",
                                  systemImage: session.isRecording ? "stop.fill" : "mic")
                        }
                        .buttonStyle(.bordered)
                        .disabled(session.isBusy)
                        if session.isRecording { MobileDictationWaveform(levels: session.levels, color: MStyle.danger).frame(height: 18) }
                    }
                    if !result.isEmpty || session.isRecording {
                        Text(session.isRecording ? (session.text.isEmpty ? "Listening\u{2026}" : session.text) : result)
                            .textFont(MSType.body).foregroundStyle(session.isRecording ? MStyle.muted : MStyle.fg)
                            .textSelection(.enabled)
                            .accessibilityLabel("Test transcript")
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 11)
            }
            // The outcome of the test, in full: a long footer would move behind the info button.
            MSNote(status)
        }
    }

    private var status: String {
        if let e = session.error { return MobileVoiceError(rawValue: e.rawValue)?.shortLabel ?? "Voice input failed" }
        guard !result.isEmpty, let ms = session.lastLatencyMs else { return "The audio isn't saved." }
        var parts = ["\(session.engine?.label ?? "Engine")", "\(ms) ms after you stopped"]
        if let l = session.detectedLanguage { parts.append(l.label) }
        if let n = session.notice { parts.append(n) }
        return parts.joined(separator: " \u{00B7} ")
    }

    private func start() {
        result = ""
        let env = store.isConnected ? EnvironmentSpeechClient(baseURL: store.baseURL) : nil
        session.start(settings: DictationSettings.load(), backends: DictationBackends(environment: env, isMac: false)) { text, final in
            if final { result = text.isEmpty ? "No speech heard." : text }
        }
        stopper?.cancel()
        stopper = Task { try? await Task.sleep(for: .seconds(8)); if session.isRecording { session.stop() } }
    }
}
