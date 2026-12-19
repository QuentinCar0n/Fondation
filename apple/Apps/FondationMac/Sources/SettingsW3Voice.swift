import AppKit
import FondationKit
import SwiftUI

// Réglages > Voice (T3 VoiceSettingsPanel, ReadAloudSettingsSection, ReadAloudKeyDialog) :
// consignes de nettoyage Built-in / Custom, dictionnaire du projet, lecture à voix haute hébergée.

enum VoiceW3 {
    /// T3 `speechPostProcessingPrompt` (réglage client) : "default" | "custom" et le texte.
    static let cleanupModeKey = "pref.voice.cleanupPromptMode"
    static let cleanupCustomKey = "pref.voice.cleanupPromptCustom"
    /// T3 DEFAULT_SPEECH_POST_PROCESSING_PROMPT, résumé : ce que fait la consigne intégrée.
    static let builtInPrompt = "Fix punctuation, numbers, lists, and spoken corrections. Keep the speaker's words and meaning; do not answer or add content."

    /// Miroirs locaux des dictionnaires du démon, lus par la dictée (MacDictation) sans réseau.
    static let sharedMirrorKey = "pref.voice.sharedDictionaryMirror"
    static func projectMirrorKey(_ id: String) -> String { "pref.voice.projectDictionaryMirror.\(id)" }
    static func projectKVKey(_ id: String) -> String { "voice.projectDictionary.\(id)" }

    /// Consigne de nettoyage effective.
    static var cleanupPrompt: String {
        let d = UserDefaults.standard
        let custom = (d.string(forKey: cleanupCustomKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return d.string(forKey: cleanupModeKey) == "custom" && !custom.isEmpty ? custom : builtInPrompt
    }

    /// Mots du dictionnaire partagé et de celui du projet (dictée).
    static func extraVocabulary(projectId: String?) -> [String] {
        let d = UserDefaults.standard
        var out = PrefJSON.decode(d.string(forKey: sharedMirrorKey) ?? "", as: [String].self) ?? []
        if let p = projectId, !p.isEmpty { out += PrefJSON.decode(d.string(forKey: projectMirrorKey(p)) ?? "", as: [String].self) ?? [] }
        return out
    }
}

/// « Instructions » de la section Cleanup : Built-in ou Custom, avec la zone de texte en Custom.
struct VoiceCleanupInstructionsRow: View {
    @AppStorage(VoiceW3.cleanupModeKey) private var mode = "default"
    @AppStorage(VoiceW3.cleanupCustomKey) private var custom = ""

    var body: some View {
        SRow("Instructions", mode == "custom" ? "Your own instructions for cleanup." : "Fix punctuation, numbers, lists, and spoken corrections.") {
            Menu {
                Button("Built-in") { mode = "default" }
                Button("Custom") {
                    if custom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { custom = VoiceW3.builtInPrompt }
                    mode = "custom"
                }
            } label: {
                SDropdownLabel(text: mode == "custom" ? "Custom" : "Built-in", width: 140)
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("Cleanup instructions")
        }
        if mode == "custom" {
            STextArea(placeholder: VoiceW3.builtInPrompt, text: Binding(get: { custom }, set: { custom = String($0.prefix(10_000)) }),
                      height: 120, label: "Custom cleanup instructions")
                .padding(.horizontal, 16).padding(.bottom, 12)
        }
    }
}

/// « Project dictionary » : mots partagés par tous ceux qui dictent dans le projet (KV du démon).
struct ProjectDictionaryRow: View {
    @Bindable var store: FondationStoreViewModel
    let projectId: String
    @State private var json = ""
    @State private var loaded = false

    private var projectName: String { store.shell?.projects.first { $0.id == projectId }?.name ?? "this project" }
    private let dictionaryLabel = "project dictionary"

    var body: some View {
        SStackRow("Project dictionary", "Used by everyone who dictates in \(projectName).") {
            SStringList(json: $json, placeholder: "Add words, separated by commas", fieldLabel: "Add a word or phrase to the \(dictionaryLabel)")
        }
        .task(id: projectId) {
            loaded = false
            let key = VoiceW3.projectKVKey(projectId)
            if let c = MacKV.cached(store, key), let s = String(data: c, encoding: .utf8) { json = s }
            if case .value(let d) = await MacKV.read(store, key), let s = String(data: d, encoding: .utf8) { json = s }
            UserDefaults.standard.set(json, forKey: VoiceW3.projectMirrorKey(projectId))
            loaded = true
        }
        .onChange(of: json) { _, v in
            guard loaded else { return }
            let body = v.isEmpty ? "[]" : v
            MacKV.write(store, VoiceW3.projectKVKey(projectId), Data(body.utf8))
            UserDefaults.standard.set(body, forKey: VoiceW3.projectMirrorKey(projectId))
        }
    }
}

/// Lignes du fournisseur hébergé (OpenAI) : clé, modèles, voix, vitesse, code, aperçu.
struct ReadAloudHostedRows: View {
    @Environment(\.colorScheme) private var scheme
    @AppStorage(HostedSpeech.modelKey) private var model = HostedSpeech.defaultModel
    @AppStorage(HostedSpeech.voiceKey) private var voice = HostedSpeech.defaultVoice
    @AppStorage("pref.readAloud.speed") private var speed = 1.0
    @AppStorage("pref.readAloud.skipCode") private var skipCode = true
    @State private var hasKey = HostedSpeech.apiKey() != nil
    @State private var managing = false
    @State private var previewing = false

    var body: some View {
        SRow("API key", hasKey ? "Stored in this Mac's keychain. Replies are sent to OpenAI only when you read one aloud." : "This environment has no OpenAI API key. Add one with the key button.") {
            SButton("Manage key", systemImage: "key") { managing = true }
                .accessibilityLabel("Manage read-aloud key")
        }
        SStackRow("Models", "The OpenAI model that reads replies aloud.") {
            VStack(spacing: 0) {
                ForEach(HostedSpeech.models, id: \.id) { m in
                    Button { model = m.id } label: {
                        HStack {
                            Text(m.label).font(SFont.ui(13)).foregroundStyle(SettingsColors.strong(scheme))
                            Text(m.id).font(.system(size: 11, design: .monospaced)).foregroundStyle(SettingsColors.muted(scheme))
                            Spacer()
                            if m.id == model { Text("Selected").font(SFont.ui(12, .medium)).foregroundStyle(T3SettingsView.accent) }
                        }
                        .padding(.horizontal, 10).frame(height: 32).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(m.id == model ? .isSelected : [])
                }
            }
            .sField()
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Read-aloud models")
        }
        SRow("Voice", "An empty value uses the provider’s default voice.") {
            SPicker(value: $voice, options: HostedSpeech.voices.map { ($0, $0.capitalized) }, width: 160, label: "Read-aloud voice")
        }
        SRow("Speed", "Playback speed.") {
            HStack(spacing: 10) {
                Text(String(format: "%.2g×", speed)).font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(SettingsColors.strong(scheme)).frame(width: 44)
                SSlider(value: $speed, range: 0.5...2, step: 0.25, label: "Read-aloud speed").frame(width: 148)
            }
        }
        SRow("Skip code blocks", "Read the prose and inline identifiers without narrating fenced code blocks.") {
            SSwitch(isOn: $skipCode, label: "Skip code blocks when reading")
        }
        SRow("Preview", "Play a short sample using the selected speech provider.") {
            SButton(previewing ? "Stop preview" : "Play preview") {
                guard let v = VoiceController.active else { return }
                if previewing { v.stop(); previewing = false } else {
                    v.speak("This is Fondation. Your agent’s response is ready to read aloud.")
                    previewing = true
                }
            }
            .disabled(!hasKey)
        }
        .sheet(isPresented: $managing) { ReadAloudKeySheet(hasKey: $hasKey) { managing = false } }
    }
}

/// Clé de lecture à voix haute (T3 ReadAloudKeyDialog), gardée au trousseau.
struct ReadAloudKeySheet: View {
    @Environment(\.colorScheme) private var scheme
    @Binding var hasKey: Bool
    let onClose: () -> Void
    @AppStorage(HostedSpeech.providerKey) private var provider = "off"
    @State private var key = ""
    @State private var confirmRemove = false

    private var active: Bool { provider == "openai" && hasKey }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(confirmRemove ? "Remove the OpenAI key?" : hasKey ? "Manage OpenAI key" : "Read replies aloud with OpenAI?")
                .font(.system(size: 16, weight: .semibold))
            if confirmRemove {
                Text("Read aloud turns off until you add a key again.").font(SFont.ui(13)).foregroundStyle(SettingsColors.muted(scheme))
            } else {
                Text("Reply text is sent to OpenAI with your key when you read it aloud. The key stays in this Mac's keychain.")
                    .font(SFont.ui(13)).foregroundStyle(SettingsColors.muted(scheme)).fixedSize(horizontal: false, vertical: true)
                Text("API key").font(SFont.ui(12, .medium))
                SecureField("", text: $key, prompt: Text("Enter API key"))
                    .textFieldStyle(.plain).font(SFont.ui(13))
                    .padding(.horizontal, 8).frame(height: 28).sField()
                    .accessibilityLabel("OpenAI API key")
                if key.contains("://") || key.hasPrefix("op:") {
                    Text("Enter an API key, not a URL or secret reference.").font(SFont.ui(12)).foregroundStyle(T3.hex(0xF87171))
                }
                if active { Text("Updating the key keeps read aloud on.").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme)) }
            }
            HStack {
                if hasKey, !confirmRemove { SButton("Remove key…", destructive: true) { confirmRemove = true } }
                Spacer()
                SButton("Cancel") { if confirmRemove { confirmRemove = false } else { onClose() } }
                if confirmRemove {
                    SButton("Remove key", destructive: true) {
                        KeychainVault.save(key: HostedSpeech.keychainKey, value: "")
                        hasKey = false
                        if provider == "openai" { provider = "off" }
                        onClose()
                    }
                } else {
                    SButton(active ? "Save key" : "Save and enable", prominent: true) {
                        KeychainVault.save(key: HostedSpeech.keychainKey, value: key.trimmingCharacters(in: .whitespacesAndNewlines))
                        hasKey = true
                        provider = "openai"
                        onClose()
                    }
                    .disabled(key.trimmingCharacters(in: .whitespaces).isEmpty || key.contains("://") || key.hasPrefix("op:"))
                }
            }
        }
        .padding(20)
        .frame(width: 440)
    }
}
