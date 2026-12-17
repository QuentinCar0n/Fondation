import SwiftUI
import AppKit
import AVFoundation
import FondationKit

// Pendants Mac des composants Voice de T3 (VoiceSettingsPanel, MicrophoneOrderList, VoiceInputSetup,
// CloudVoiceConfiguration) : test du micro, liste des micros enregistrés, mémoire du modèle, carte
// d'installation, ajouts à la liste des modèles, clé cloud et connexion OpenRouter.

/// Petit badge de liste (In use, Selected, Recommended, Not connected...).
struct VoiceBadge: View {
    @Environment(\.colorScheme) private var scheme
    let text: String
    var accent = false
    var help: String? = nil
    init(_ text: String, accent: Bool = false, help: String? = nil) { self.text = text; self.accent = accent; self.help = help }
    var body: some View {
        Text(text).font(SFont.ui(11))
            .foregroundStyle(accent ? T3.hex(0x00D492) : SettingsColors.muted(scheme))
            .padding(.horizontal, 4).frame(height: 16)
            .background(RoundedRectangle(cornerRadius: 4).fill(accent ? T3.hex(0x00BC7D, 0.12) : SettingsColors.muted(scheme).opacity(0.12)))
            .help(help ?? "")
    }
}

// MARK: - Test du micro (T3 MicrophoneTest)

@MainActor
@Observable
final class VoiceMicTest {
    enum Phase: Equatable { case idle, starting, recording, ready }
    static let limit = 10.0
    var phase: Phase = .idle
    var elapsed = 0.0
    var error: String?
    var playing = false
    var position = 0.0
    var duration = 0.0
    @ObservationIgnored private var recorder: AVAudioRecorder?
    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var ticker: Timer?
    @ObservationIgnored private var unplug: NSObjectProtocol?
    @ObservationIgnored private let url = FileManager.default.temporaryDirectory.appendingPathComponent("fondation-mic-test.m4a")

    func start(deviceId: String?) {
        error = nil
        let discovery = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified)
        guard !discovery.devices.isEmpty else { error = "No microphone found."; return }
        phase = .starting
        // Bloc appelé sur une file quelconque : `@Sendable` pour qu'il n'hérite pas du main actor (sinon plantage Swift 6).
        AVCaptureDevice.requestAccess(for: .audio) { @Sendable granted in
            Task { @MainActor in
                guard self.phase == .starting else { return }
                guard granted else { self.phase = .idle; self.error = "Could not record microphone audio. Try again."; return }
                self.record(deviceId: deviceId)
            }
        }
    }

    private func record(deviceId: String?) {
        let devices = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified).devices
        try? FileManager.default.removeItem(at: url)
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 1]
        guard let r = try? AVAudioRecorder(url: url, settings: settings), r.record(forDuration: Self.limit) else {
            phase = .idle
            error = "Could not record microphone audio. Try again."
            return
        }
        recorder = r
        elapsed = 0
        phase = .recording
        let watched = devices.first { $0.uniqueID == deviceId } ?? AVCaptureDevice.default(for: .audio)
        unplug = NotificationCenter.default.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: watched, queue: .main) { _ in
            Task { @MainActor in
                guard self.phase == .recording else { return }
                self.discard()
                self.error = "The microphone disconnected."
            }
        }
        tick { [weak self] in
            guard let self else { return }
            self.elapsed = min(Self.limit, self.recorder?.currentTime ?? self.elapsed)
            if self.recorder?.isRecording != true { self.finish() }
        }
    }

    func finish() {
        guard phase == .recording else { return }
        stopTicker()
        recorder?.stop()
        recorder = nil
        dropObserver()
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        guard size > 0, let p = try? AVAudioPlayer(contentsOf: url), p.duration > 0.1 else {
            phase = .idle
            error = "No audio was recorded. Try again."
            return
        }
        player = p
        duration = p.duration
        position = 0
        phase = .ready
    }

    func togglePlay() {
        guard let p = player else { return }
        if playing { p.pause(); playing = false; stopTicker(); return }
        guard p.play() else { error = "Could not play this recording. Try recording again."; return }
        playing = true
        tick { [weak self] in
            guard let self, let p = self.player else { return }
            self.position = p.currentTime
            if !p.isPlaying { self.playing = false; self.position = 0; self.stopTicker() }
        }
    }

    func seek(_ t: Double) {
        position = t
        player?.currentTime = t
    }

    func discard() {
        stopTicker()
        recorder?.stop()
        recorder = nil
        player?.stop()
        player = nil
        playing = false
        dropObserver()
        try? FileManager.default.removeItem(at: url)
        phase = .idle
        elapsed = 0
        position = 0
    }

    private func tick(_ f: @escaping @MainActor () -> Void) {
        stopTicker()
        ticker = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in Task { @MainActor in f() } }
    }
    private func stopTicker() { ticker?.invalidate(); ticker = nil }
    private func dropObserver() { if let u = unplug { NotificationCenter.default.removeObserver(u) }; unplug = nil }

    static func clock(_ s: Double) -> String { "\(Int(s) / 60):" + String(format: "%02d", Int(s) % 60) }
}

struct VoiceMicTestRow: View {
    @Environment(\.colorScheme) private var scheme
    let deviceId: String?
    @State private var test = VoiceMicTest()

    var body: some View {
        SRow("Test microphone", detail) {
            HStack(spacing: 8) {
                switch test.phase {
                case .idle:
                    SButton("Record", systemImage: "mic") { test.start(deviceId: deviceId) }
                case .starting:
                    SMuted("Opening microphone…")
                    SIconButton(icon: "x", label: "Cancel microphone test") { test.discard() }
                case .recording:
                    Text("\(VoiceMicTest.clock(test.elapsed)) / \(VoiceMicTest.clock(VoiceMicTest.limit))")
                        .font(SFont.ui(12).monospacedDigit()).foregroundStyle(SettingsColors.muted(scheme))
                        .accessibilityLabel("Recording time")
                    SButton("Stop", systemImage: "stop.fill") { test.finish() }
                    SIconButton(icon: "x", label: "Cancel microphone test") { test.discard() }
                case .ready:
                    SIconButton(icon: test.playing ? "pause" : "play", label: test.playing ? "Pause recording" : "Play recording") { test.togglePlay() }
                    Slider(value: Binding(get: { test.position }, set: { test.seek($0) }), in: 0...max(test.duration, 0.1))
                        .frame(width: 110).controlSize(.small)
                        .accessibilityLabel("Recording playback position")
                    SButton("Record again") { test.discard(); test.start(deviceId: deviceId) }
                    SIconButton(icon: "x", label: "Discard recording") { test.discard() }
                }
            }
        }
        .onDisappear { test.discard() }
    }

    private var detail: String {
        if let e = test.error { return e }
        if !MicTester.hasUsageDescription { return "Microphone access is not declared in this build (NSMicrophoneUsageDescription)." }
        return "Record ten seconds and play it back. The audio stays on this device."
    }
}

// MARK: - Liste des micros (T3 MicrophoneOrderList)

enum VoiceMicNames {
    static let key = "pref.voice.micNames"
    static func load() -> [String: String] { PrefJSON.decode(UserDefaults.standard.string(forKey: key) ?? "", as: [String: String].self) ?? [:] }
    static func remember(_ mics: [(id: String, name: String)]) {
        var all = load()
        for m in mics { all[m.id] = m.name }
        UserDefaults.standard.set(PrefJSON.encode(all), forKey: key)
    }
}

struct VoiceMicrophoneList: View {
    @Environment(\.colorScheme) private var scheme
    @AppStorage(Pref.micOrder) private var micOrderJSON = ""
    @State private var connected: [(id: String, name: String)] = []
    var onFirst: (String?) -> Void = { _ in }

    struct Mic: Identifiable { let id: String; let name: String; let saved: Bool }

    private var order: [String] { PrefJSON.decode(micOrderJSON, as: [String].self) ?? [] }

    private var mics: [Mic] {
        let names = VoiceMicNames.load()
        let live = [(id: "system", name: "System default")] + connected
        var rows = live.map { Mic(id: $0.id, name: $0.name, saved: false) }
        for id in order where !rows.contains(where: { $0.id == id }) {
            rows.append(Mic(id: id, name: names[id] ?? "Saved microphone", saved: true))
        }
        return rows.sorted { (order.firstIndex(of: $0.id) ?? Int.max) < (order.firstIndex(of: $1.id) ?? Int.max) }
    }

    private var inUse: String? { mics.first { !$0.saved }?.id }

    var body: some View {
        SStackRow(title: "Microphone", detail: "Voice input uses the first connected microphone in this list.", accessory: {
            SButton("", systemImage: "arrow.clockwise") { refresh() }
                .accessibilityLabel("Refresh microphones")
        }) {
            VStack(spacing: 0) {
                ForEach(Array(mics.enumerated()), id: \.element.id) { i, m in
                    if i > 0 { Rectangle().fill(SettingsColors.divider(scheme)).frame(height: 1) }
                    row(i, m)
                }
            }
            .padding(1)
            .sBorder(scheme == .dark ? Color.white.opacity(0.048) : Color.black.opacity(0.06), radius: 8)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Microphones, preferred first")
        }
        .onAppear { refresh() }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasConnectedNotification)) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasDisconnectedNotification)) { _ in refresh() }
    }

    private func row(_ i: Int, _ m: Mic) -> some View {
        HStack(spacing: 8) {
            Text("\(i + 1)").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme)).frame(width: 16, height: 16)
            HStack(spacing: 7) {
                Text(m.name).font(SFont.ui(14)).foregroundStyle(m.saved ? SettingsColors.muted(scheme) : SettingsColors.strong(scheme)).lineLimit(1)
                if m.id == inUse { VoiceBadge("In use", accent: true) }
                if m.saved { VoiceBadge("Not connected") }
            }
            Spacer(minLength: 8)
            if m.saved {
                SIconButton(icon: "x", label: "Forget \(m.name)") { forget(m.id) }
            }
            SIconButton(icon: "arrow-up", label: "Move \(m.name) up") { move(m.id, -1) }.disabled(i == 0)
            SIconButton(icon: "arrow-down", label: "Move \(m.name) down") { move(m.id, 1) }.disabled(i == mics.count - 1)
        }
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .frame(height: 36)
    }

    private func refresh() {
        let s = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified)
        connected = s.devices.map { (id: $0.uniqueID, name: $0.localizedName) }
        VoiceMicNames.remember(connected)
        onFirst(inUse == "system" ? nil : inUse)
    }

    private func move(_ id: String, _ delta: Int) {
        var ids = mics.map(\.id)
        guard let i = ids.firstIndex(of: id) else { return }
        let j = i + delta
        guard j >= 0, j < ids.count else { return }
        ids.swapAt(i, j)
        micOrderJSON = PrefJSON.encode(ids)
        onFirst(inUse == "system" ? nil : inUse)
    }

    private func forget(_ id: String) {
        micOrderJSON = PrefJSON.encode(mics.map(\.id).filter { $0 != id })
    }
}

// MARK: - Mémoire du modèle (T3 « Model memory » et « Unload model »)

enum VoiceDaemon {
    static func call(_ base: URL, _ method: String, _ path: String, json: [String: Any]? = nil) async -> (Int, Data) {
        var r = URLRequest(url: base.appendingPathComponent(path))
        r.httpMethod = method
        r.timeoutInterval = 15
        if let json {
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.httpBody = try? JSONSerialization.data(withJSONObject: json)
        }
        guard let (d, resp) = try? await URLSession.shared.data(for: r) else { return (0, Data()) }
        return ((resp as? HTTPURLResponse)?.statusCode ?? 0, d)
    }
}

struct VoiceModelMemoryRows: View {
    @Bindable var store: FondationStoreViewModel
    @State private var state: String?
    @State private var timeout = 300
    @State private var loaded = false
    @State private var note: String?
    @State private var failed = false

    var body: some View {
        SRow("Model memory", detail) {
            SButton("Unload now") { Task { await unload() } }.disabled(state != "loaded")
        }
        SRow("Unload model", "Release the model’s memory on the environment after it sits idle.") {
            SIntPicker(value: $timeout, options: [(0, "Immediately"), (120, "After 2 min"), (300, "After 5 min"), (600, "After 10 min"), (900, "After 15 min"), (3600, "After 1 hour")], width: 160, label: "Unload model")
        }
        .onChange(of: timeout) { _, v in
            guard loaded else { return }
            Task {
                let (code, _) = await VoiceDaemon.call(store.baseURL, "PUT", "api/voice/unload-timeout", json: ["secs": v])
                note = (200..<300).contains(code) ? nil : "Couldn’t save this change. Check your connection and try again."
            }
        }
        .task {
            while !Task.isCancelled {
                await poll()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private var detail: String {
        if let note { return note }
        if failed { return "Could not unload the model" }
        switch state {
        case "busy": return "The speech engine is busy."
        case "loaded": return "The model reloads the next time you transcribe."
        case "unloaded": return "No speech model is loaded."
        default: return "Model memory status is unavailable."
        }
    }

    private func poll() async {
        let s = await EnvironmentSpeechClient(baseURL: store.baseURL).status(timeout: 3)
        state = s?.modelLoadState
        if !loaded, let t = s?.modelUnloadTimeoutSecs { timeout = t }
        try? await Task.sleep(for: .milliseconds(50))
        loaded = true
    }

    private func unload() async {
        let (code, _) = await VoiceDaemon.call(store.baseURL, "POST", "api/voice/unload")
        failed = !(200..<300).contains(code)
        await poll()
    }
}

// MARK: - Carte d'installation (T3 VoiceInputSetup)

struct VoiceModelSetupCard: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    let catalog: DaemonSpeechModels
    let pick: DaemonSpeechModel?
    @State private var starting = false

    var body: some View {
        let installed = catalog.models.contains { $0.state == "installed" }
        SRow(installed ? "Ready to dictate" : "Set up dictation", subtitle) {
            if !installed, let m = pick {
                if m.state == "downloading" || m.state == "verifying" {
                    SMuted("\(Int(m.progress * 100))% downloaded")
                } else if starting {
                    SMuted("Starting download…")
                } else {
                    SMuted("\(m.size / 1_000_000) MB")
                    SButton("Download model", systemImage: "arrow.down.circle", prominent: true) {
                        starting = true
                        Task { await catalog.send(store.baseURL, "POST", "\(m.id)/install"); starting = false }
                    }
                }
            }
        }
    }

    private var subtitle: String {
        if catalog.models.contains(where: { $0.state == "installed" }) { return "Pick a microphone, then start talking." }
        let destination = Host.current().localizedName ?? "this Mac"
        return "Download a speech model once. Your audio is transcribed on \(destination)."
    }
}

// MARK: - Badges de modèle par langue, tri et « Use existing »

enum VoiceModelRanking {
    /// Rôle d'un modèle pour la langue choisie : Recommended, Faster, More accurate (comme T3).
    static func badge(_ id: String, language: String) -> String? {
        let english = language.hasPrefix("en")
        switch (english, id) {
        case (true, "whisper-large-v3-turbo-q5"): return "Recommended"
        case (true, "whisper-base-en"): return "Faster"
        case (true, "whisper-large-v3-turbo"): return "More accurate"
        case (false, "whisper-large-v3-turbo"): return "Recommended"
        case (false, "whisper-large-v3-turbo-q5"): return "Faster"
        default: return nil
        }
    }
    static func recommended(_ models: [DaemonSpeechModel], language: String) -> DaemonSpeechModel? {
        models.first { badge($0.id, language: language) == "Recommended" } ?? models.first
    }
    static let sorts: [(String, String)] = [("recommended", "Recommended"), ("name", "Name"), ("size", "Size")]
    static func sort(_ models: [DaemonSpeechModel], by key: String, language: String) -> [DaemonSpeechModel] {
        switch key {
        case "name": return models.sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
        case "size": return models.sorted { $0.size < $1.size }
        default:
            let rank = ["Recommended": 0, "Faster": 1, "More accurate": 2]
            return models.sorted { (rank[badge($0.id, language: language) ?? ""] ?? 9) < (rank[badge($1.id, language: language) ?? ""] ?? 9) }
        }
    }
}

struct VoiceSortMenu: View {
    @Binding var sort: String
    @Binding var downloadedOnly: Bool
    var body: some View {
        let name = VoiceModelRanking.sorts.first { $0.0 == sort }?.1 ?? "Recommended"
        Menu {
            Picker("Sort by", selection: $sort) { ForEach(VoiceModelRanking.sorts, id: \.0) { Text($0.1).tag($0.0) } }
            Toggle("Downloaded only", isOn: $downloadedOnly)
        } label: { LucideIcon(name: "list-filter", size: 14) }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel(downloadedOnly ? "Sort and filter models: \(name), downloaded only" : "Sort and filter models: \(name)")
    }
}

struct VoiceUseExistingRow: View {
    @Bindable var store: FondationStoreViewModel
    let catalog: DaemonSpeechModels
    @State private var path = ""
    @State private var error: String?

    var body: some View {
        SRow("Use existing", error ?? "A whisper.cpp model already on this Mac. The file stays where it is.") {
            HStack(spacing: 7) {
                STextField(placeholder: "~/models/ggml-large-v3.bin", text: $path, width: 200, mono: true) { Task { await link() } }
                    .accessibilityLabel("Path to a model file or folder already on this environment")
                SButton("Use existing") { Task { await link() } }.disabled(path.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
    }

    private func link() async {
        let (code, data) = await VoiceDaemon.call(store.baseURL, "POST", "api/speech/models/link", json: ["path": path.trimmingCharacters(in: .whitespaces)])
        if (200..<300).contains(code) {
            error = nil
            path = ""
        } else {
            let reason = String(data: data, encoding: .utf8).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
            error = "Could not use a model from that path" + (reason.isEmpty || reason.count > 120 ? "" : ": \(reason)")
        }
        await catalog.load(store.baseURL)
    }
}

// MARK: - OpenRouter (connexion OAuth PKCE par le démon, liste publique des modèles)

struct VoiceOpenRouterRows: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    @Binding var model: String
    let hasKey: Bool
    var onSignedIn: () -> Void
    @State private var flow = "idle"
    @State private var listed: Set<String>?
    @State private var listFailed = false

    private var effective: String { model.isEmpty ? CloudSpeechProvider.openrouter.defaultModel : model }
    private var environment: String { store.shell?.environment.name ?? Host.current().localizedName ?? "This Mac" }

    var body: some View {
        if !hasKey || flow != "idle" {
            SRow("OpenRouter", flowDetail) {
                SButton("Sign in with OpenRouter", systemImage: "person.crop.circle") { Task { await signIn() } }
                    .disabled(flow == "pending")
            }
        }
        SRow("OpenRouter model", modelDetail) {
            HStack(spacing: 7) {
                STextField(placeholder: CloudSpeechProvider.openrouter.defaultModel, text: $model, width: 220, mono: true)
                if listFailed { SSmallButton("Retry loading models") { Task { await loadList() } } }
            }
        }
        .task { await loadList() }
        SRow("Privacy", "After you stop, \(environment) sends the recording to OpenRouter. OpenRouter chooses who runs your model. \(brand) requests zero data retention; your OpenRouter account may allow safety retention.") { EmptyView() }
    }

    private var brand: String { "Fondation" }

    private var flowDetail: String {
        switch flow {
        case "pending": return "Finish signing in on OpenRouter, then come back here."
        case "expired": return "This OpenRouter sign-in expired. Sign in again."
        case "rejected": return "OpenRouter didn’t accept this code. Sign in again."
        case "failed": return "Couldn’t save this change. Check your connection and try again."
        default: return "Sign in to create a key for dictation. It is saved in the Fondation vault."
        }
    }

    private var modelDetail: String {
        if let listed, !listed.contains(effective) {
            return "OpenRouter no longer lists \(effective). Dictation stays off until you choose another model."
        }
        return "The OpenRouter model that transcribes your dictation."
    }

    /// Liste publique des modèles (GET sans clé ni contenu) : vérifie que le modèle existe toujours.
    private func loadList() async {
        var r = URLRequest(url: URL(string: "https://openrouter.ai/api/v1/models")!)
        r.timeoutInterval = 10
        guard let (d, resp) = try? await URLSession.shared.data(for: r), (resp as? HTTPURLResponse)?.statusCode == 200,
              let rows = (try? JSONSerialization.jsonObject(with: d) as? [String: Any])?["data"] as? [[String: Any]] else {
            listFailed = true
            return
        }
        listFailed = false
        listed = Set(rows.compactMap { $0["id"] as? String })
    }

    private func signIn() async {
        let (code, data) = await VoiceDaemon.call(store.baseURL, "POST", "api/voice/openrouter/start")
        guard (200..<300).contains(code),
              let s = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["url"] as? String,
              let url = URL(string: s) else { flow = "failed"; return }
        flow = "pending"
        NSWorkspace.shared.open(url)
        for _ in 0..<300 {
            try? await Task.sleep(for: .seconds(2))
            let (_, d) = await VoiceDaemon.call(store.baseURL, "GET", "api/voice/openrouter/status")
            let st = (try? JSONSerialization.jsonObject(with: d) as? [String: Any])?["state"] as? String ?? "pending"
            if st == "done" { flow = "idle"; onSignedIn(); return }
            if st != "pending" { flow = st; return }
        }
        flow = "expired"
    }
}
