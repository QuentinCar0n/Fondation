import SwiftUI
import AppKit
import Speech
import FondationKit

// Lignes Voice de T3 (_chat.settings.voice) qui n'apparaissent qu'avec un moteur choisi :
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

    static var modelsDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("Fondation/Models/whisper", isDirectory: true)
    }
}

/// Modèles whisper.cpp (ggml) proposés au téléchargement.
struct LocalSpeechModel: Identifiable, Hashable {
    let id: String
    let name: String
    let size: String
    let note: String
    var url: URL { URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-\(id).bin")! }
    var file: URL { VoicePrefs.modelsDirectory.appendingPathComponent("ggml-\(id).bin") }

    static let all: [LocalSpeechModel] = [
        .init(id: "large-v3-turbo", name: "Whisper Large v3 Turbo", size: "1.6 GB", note: "Recommended"),
        .init(id: "small", name: "Whisper Small", size: "488 MB", note: "Faster"),
        .init(id: "base", name: "Whisper Base", size: "148 MB", note: "Fastest"),
        .init(id: "medium", name: "Whisper Medium", size: "1.5 GB", note: "More accurate"),
        .init(id: "tiny", name: "Whisper Tiny", size: "78 MB", note: "Smallest"),
    ]
}

@MainActor
final class LocalModelDownloads: NSObject, ObservableObject, URLSessionDownloadDelegate {
    @Published var progress: [String: Double] = [:]
    @Published var failed: Set<String> = []
    @Published var tick = 0
    private var tasks: [String: URLSessionDownloadTask] = [:]
    private lazy var session = URLSession(configuration: .default, delegate: self, delegateQueue: .main)

    func isDownloaded(_ m: LocalSpeechModel) -> Bool { FileManager.default.fileExists(atPath: m.file.path) }

    func download(_ m: LocalSpeechModel) {
        failed.remove(m.id)
        let t = session.downloadTask(with: m.url)
        t.taskDescription = m.id
        tasks[m.id] = t
        progress[m.id] = 0
        t.resume()
    }

    func cancel(_ m: LocalSpeechModel) {
        tasks[m.id]?.cancel()
        tasks[m.id] = nil
        progress[m.id] = nil
    }

    func delete(_ m: LocalSpeechModel) {
        try? FileManager.default.removeItem(at: m.file)
        tick += 1
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let id = downloadTask.taskDescription ?? ""
        let p = totalBytesExpectedToWrite > 0 ? Double(totalBytesWritten) / Double(totalBytesExpectedToWrite) : 0
        MainActor.assumeIsolated { progress[id] = p }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let id = downloadTask.taskDescription ?? ""
        guard let m = LocalSpeechModel.all.first(where: { $0.id == id }) else { return }
        try? FileManager.default.createDirectory(at: VoicePrefs.modelsDirectory, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: m.file)
        let ok = (try? FileManager.default.moveItem(at: location, to: m.file)) != nil
        MainActor.assumeIsolated {
            progress[id] = nil
            tasks[id] = nil
            if !ok { failed.insert(id) }
            tick += 1
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, (error as NSError).code != NSURLErrorCancelled else { return }
        let id = task.taskDescription ?? ""
        MainActor.assumeIsolated { progress[id] = nil; failed.insert(id) }
    }
}

/// Ligne « Language » pour Apple Speech (macOS dictation).
struct VoiceLanguageRow: View {
    @AppStorage(VoicePrefs.language) private var language = "auto"

    private var options: [(String, String)] {
        let locales = SFSpeechRecognizer.supportedLocales()
            .map { ($0.identifier, Locale.current.localizedString(forIdentifier: $0.identifier) ?? $0.identifier) }
            .sorted { $0.1 < $1.1 }
        return [("auto", "Automatic")] + locales
    }

    var body: some View {
        SRow("Language", "Automatic uses your Mac\u{2019}s language. The first use of a language downloads it.") {
            SPicker(value: $language, options: options, width: 200, label: "Transcription language")
        }
    }
}

/// Lignes du modèle local (« Whisper (local) ») : modèles, chemin existant, streaming, matériel, déchargement.
struct VoiceLocalModelRows: View {
    @Environment(\.colorScheme) private var scheme
    @StateObject private var downloads = LocalModelDownloads()
    @AppStorage(VoicePrefs.localModel) private var selected = ""
    @AppStorage(VoicePrefs.streaming) private var streaming = true
    @AppStorage(VoicePrefs.hardware) private var hardware = "auto"
    @AppStorage(VoicePrefs.unloadAfter) private var unloadAfter = 5
    @State private var search = ""
    @State private var existingPath = ""
    @State private var pathError = false

    private var models: [LocalSpeechModel] {
        let q = search.lowercased()
        return LocalSpeechModel.all.filter { q.isEmpty || $0.name.lowercased().contains(q) }
    }

    var body: some View {
        SStackRow("Transcription models", "Download a speech model once. Your audio is transcribed on your transcription environment.") {
            VStack(alignment: .leading, spacing: 8) {
                STextField(placeholder: "Search transcription models", text: $search, width: nil)
                    .accessibilityLabel("Search transcription models")
                VStack(spacing: 0) {
                    if models.isEmpty {
                        Text("No transcription model matches.").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme)).padding(10)
                    }
                    ForEach(Array(models.enumerated()), id: \.element.id) { i, m in
                        if i > 0 { Rectangle().fill(SettingsColors.divider(scheme)).frame(height: 1) }
                        modelRow(m)
                    }
                }
                .id(downloads.tick)
                .padding(1)
                .sBorder(scheme == .dark ? Color.white.opacity(0.048) : Color.black.opacity(0.06), radius: 8)
                HStack(spacing: 7) {
                    STextField(placeholder: "Already downloaded elsewhere? Paste the model file or folder path", text: $existingPath, width: nil)
                        .accessibilityLabel("Path to a model file or folder already on this environment")
                    SButton("Use existing") {
                        let p = (existingPath.trimmingCharacters(in: .whitespaces) as NSString).expandingTildeInPath
                        if FileManager.default.fileExists(atPath: p) { selected = "path:\(p)"; pathError = false } else { pathError = true }
                    }
                    .disabled(existingPath.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                if pathError {
                    Text("No speech model file was found at that path.").font(SFont.ui(12)).foregroundStyle(T3.hex(0xF87171))
                }
                if selected.hasPrefix("path:") {
                    Text(String(selected.dropFirst(5))).font(.system(size: 11, design: .monospaced)).foregroundStyle(SettingsColors.muted(scheme))
                }
            }
        }
        SRow("Streaming transcription", "Transcribe while recording. Turn off to transcribe after stopping, which may help when live transcription falls behind.") {
            SSwitch(isOn: $streaming, label: "Streaming transcription")
        }
        SRow("Hardware", "Auto uses the environment\u{2019}s GPU when it has one.") {
            SPicker(value: $hardware, options: [("auto", "Auto"), ("cpu", "CPU"), ("gpu", "Selected GPU")], width: 160, label: "Transcription hardware")
        }
        SRow("Unload model", "Release the model\u{2019}s memory on the environment after it sits idle.") {
            SIntPicker(value: $unloadAfter, options: [(0, "Immediately"), (2, "After 2 min"), (5, "After 5 min"), (10, "After 10 min"), (15, "After 15 min"), (60, "After 1 hour")], width: 160, label: "Unload model")
        }
        SRow("Model memory", "No speech model is loaded.") {
            SButton("Unload now") {}.disabled(true)
        }
    }

    private func modelRow(_ m: LocalSpeechModel) -> some View {
        let isSel = selected == m.id
        let have = downloads.isDownloaded(m)
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(m.name).font(SFont.ui(13, .medium)).foregroundStyle(SettingsColors.strong(scheme))
                    Text(m.note).font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme))
                }
                Text(m.size).font(SFont.ui(11)).foregroundStyle(SettingsColors.muted(scheme))
            }
            Spacer()
            if let p = downloads.progress[m.id] {
                ProgressView(value: p).frame(width: 90).accessibilityLabel("Speech model download progress")
                SSmallButton("Cancel") { downloads.cancel(m) }.accessibilityLabel("Cancel download")
            } else if have {
                if isSel {
                    SMuted("Selected")
                } else {
                    SSmallButton("Use model") { selected = m.id }
                }
                SIconButton(icon: "trash-2", label: "Delete \(m.name)") {
                    downloads.delete(m)
                    if selected == m.id { selected = "" }
                }
            } else {
                if downloads.failed.contains(m.id) { SMuted("Could not download the model") }
                SSmallButton("Download", icon: "download") { downloads.download(m) }
                    .accessibilityLabel("Download \(m.name)")
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 48)
    }
}

/// Lignes de Cleanup visibles quand « Clean up transcripts » est activé.
struct VoiceCleanupExtraRows: View {
    @Bindable var store: FondationStoreViewModel
    @AppStorage(VoicePrefs.correctionCue) private var cue = ""
    @AppStorage(VoicePrefs.separateCleanupModel) private var separate = false
    @AppStorage(VoicePrefs.cleanupModel) private var model = ""

    var body: some View {
        SRow("Correction cue", "The phrase you say to fix a mistake, like \u{201C}scratch that\u{201D}.") {
            STextField(placeholder: "scratch that", text: $cue, width: 176).accessibilityLabel("Correction cue")
        }
        SRow("Use a separate cleanup model", "Model for transcript cleanup, such as a cheaper or faster one. When disabled, use the text generation model configured for this environment.") {
            HStack(spacing: 8) {
                if separate { SModelPicker(store: store, value: $model, width: 240, label: "Cleanup model") }
                SSwitch(isOn: $separate, label: "Use a separate cleanup model")
            }
        }
    }
}
