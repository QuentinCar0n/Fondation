import AVFoundation
import FondationKit
import Speech
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// Vues du composer iOS calquées sur T3 mobile (viewport 393 x 852) :
// 1. MobileTriggerMenu    : tiroir des déclencheurs `@` `$` `/` `#` au-dessus du composer.
// 2. MobileModelPicker    : popover modèle empilé (rail providers + recherche, "Reasoning", "Permissions").
// 3. MobileDictation      : dictée (Speech) et pilule d'erreur T3 ("Mic blocked", Settings / Retry / Record again).

// MARK: - 1. Tiroir des déclencheurs

struct MobileTriggerMenu: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var controller: ComposerTriggerController
    let onSelect: (ComposerTriggerItem) -> Void
    let onViewInstructions: (String) -> Void

    private var surface: Color { scheme == .dark ? T3.hex(0x101010) : T3.hex(0xFFFFFF, 0.96) }
    private var secondary: Color { T3.fgMuted(scheme) }

    var body: some View {
        if let trigger = controller.trigger {
            VStack(alignment: .leading, spacing: 0) {
                if let text = controller.placeholderText {
                    Text(text)
                        .font(.system(size: 12))
                        .foregroundStyle(secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 20)
                        .padding(.top, 14)
                        .padding(.bottom, 13)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(controller.items.enumerated()), id: \.element.id) { idx, item in
                                if let header = SkillSourceKind.groupHeader(controller.items, at: idx, query: trigger.query) {
                                    Text(header)
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(secondary)
                                        .padding(.horizontal, 8)
                                        .frame(height: 28, alignment: .bottomLeading)
                                        .accessibilityAddTraits(.isHeader)
                                }
                                row(item, kind: trigger.kind, highlighted: idx == controller.highlighted)
                            }
                        }
                        .padding(8)
                    }
                    .scrollIndicators(.never)
                    .frame(height: min(288, CGFloat(controller.items.count) * 36 + 16))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                UnevenRoundedRectangle(topLeadingRadius: 16, bottomLeadingRadius: 0, bottomTrailingRadius: 0,
                                       topTrailingRadius: 16, style: .continuous)
                    .fill(surface)
                    .overlay(UnevenRoundedRectangle(topLeadingRadius: 16, bottomLeadingRadius: 0, bottomTrailingRadius: 0,
                                                    topTrailingRadius: 16, style: .continuous)
                        .strokeBorder(Color.white.opacity(scheme == .dark ? 0.05 : 0), lineWidth: 1))
                    .shadow(color: .black.opacity(0.6), radius: 16, y: 10)
            )
            .padding(.horizontal, 12)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(trigger.kind.menuTitle)
        }
    }

    private func row(_ item: ComposerTriggerItem, kind: ComposerTriggerKind, highlighted: Bool) -> some View {
        Button { onSelect(item) } label: {
            HStack(spacing: 8) {
                glyph(item.glyph)
                (Text(item.titlePrefix ?? "").foregroundColor(secondary) + Text(item.title).foregroundColor(T3.fg(scheme)))
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .layoutPriority(1)
                if let sub = item.subtitle {
                    Text(sub).font(.system(size: 12)).foregroundStyle(secondary).lineLimit(1).truncationMode(.tail)
                }
                Spacer(minLength: 0)
                if let badge = item.badge {
                    Text(kind == .skill ? badge.skillLabel : badge.label)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(secondary)
                        .padding(.horizontal, 6)
                        .frame(height: 18)
                        .background(T3.pill(scheme))
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 36)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(highlighted ? Color.white.opacity(scheme == .dark ? 0.04 : 0) : .clear)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel((item.titlePrefix ?? "") + item.title)
        .contextMenu {
            if let path = item.instructionsPath {
                Button("View instructions") { onViewInstructions(path) }
            }
        }
    }

    @ViewBuilder private func glyph(_ g: ComposerItemGlyph) -> some View {
        switch g {
        case .none: EmptyView()
        case .folder: T3Icon(name: .folder, size: 16, color: secondary)
        case .file(let token):
            let tint = FileIconToken.colors[token] ?? FileIconToken.colors["default"]!
            Image(systemName: "doc.fill").font(.system(size: 13))
                .foregroundStyle(T3.hex(scheme == .dark ? tint.1 : tint.0))
                .frame(width: 16, height: 16)
        case .pullRequest(let state):
            T3Icon(name: .gitPullRequest, size: 16, color: prColor(state))
                .accessibilityLabel(state.capitalized)
        }
    }

    private func prColor(_ state: String) -> Color {
        switch state {
        case "merged": return T3.hex(0xA371F7)
        case "closed": return T3.removed
        case "draft": return T3.fgMuted(scheme)
        default: return T3.added
        }
    }
}

/// Feuille "View instructions" : contenu du fichier SKILL.md / commande.
struct MobileInstructionsSheet: View {
    @Environment(\.dismiss) private var dismiss
    let path: String
    var body: some View {
        NavigationStack {
            ScrollView {
                Text((try? String(contentsOfFile: path, encoding: .utf8)) ?? path)
                    .font(.system(size: 13, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                    .textSelection(.enabled)
            }
            .navigationTitle((path as NSString).lastPathComponent)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .preferredColorScheme(.dark)
    }
}

// MARK: - 2. Sélecteur de modèle

struct MobileModelOption: Identifiable, Hashable {
    let id: String
    let label: String
    let provider: String
    /// Descripteur T3 `fastMode` du modèle (`supports_fast_mode`, règle Claude par défaut).
    var supportsFast: Bool = false
    /// Descripteur T3 `agent` (OpenCode : build, plan).
    var agents: [String] = []
    /// [wave19] Descripteurs T3 `select` génériques du modèle.
    var selects: [ModelSelectDescriptor] = []
    /// [threads-A] T3 usesChatGptSharing(provider): the model's provider draws on a ChatGPT plan.
    var chatGptSharing: Bool = false
    var authEmail: String? = nil

    /// "claude-opus-5-5" ou "Claude Opus 5.5" -> "Opus 5.5" (libellé court T3).
    var shortLabel: String { MobileModelOption.short(label) }

    static func short(_ raw: String) -> String {
        var words: [String] = []
        for part in raw.split(whereSeparator: { $0 == "-" || $0 == " " }).map(String.init)
        where !["claude", "gpt"].contains(part.lowercased()) {
            if part.allSatisfy(\.isNumber), let last = words.last, last.allSatisfy({ $0.isNumber || $0 == "." }) {
                words[words.count - 1] = last + "." + part
            } else {
                words.append(part.prefix(1).uppercased() + part.dropFirst())
            }
        }
        return words.isEmpty ? raw : words.joined(separator: " ")
    }

    static let claudeDefaults: [MobileModelOption] = [
        .init(id: "claude-opus-5-5", label: "Claude Opus 5.5", provider: "Claude", supportsFast: true),
        .init(id: "claude-sonnet-5-5", label: "Claude Sonnet 5.5", provider: "Claude"),
        .init(id: "claude-fable-5-2", label: "Claude Fable 5.2", provider: "Claude", supportsFast: true),
        .init(id: "claude-haiku-5-5", label: "Claude Haiku 5.5", provider: "Claude"),
        .init(id: "claude-opus-4-6", label: "Claude Opus 4.6", provider: "Claude", supportsFast: true),
    ]

    /// Modèles du daemon par provider, les 4 Claude d'abord (comme le Mac).
    /// [threads-B] T3 lib/modelOptions.ts computeModelOptions : seuls les providers activés, installés et
    /// authentifiés donnent des modèles (un provider désactivé n'est plus dans /api/providers ; `available`
    /// faux = non installé ; `authRequired` = non authentifié). Les Claude d'abord, comme le Mac.
    static func merged(_ providers: [ProviderInstanceStatus]) -> [MobileModelOption] {
        let usable = providers.filter { $0.available && $0.authRequired == nil }
        let isClaude = { (p: ProviderInstanceStatus) in p.driverKind == "claude" || p.label.lowercased().contains("claude") }
        var out: [MobileModelOption] = []
        var seen = Set<String>()
        for p in usable.filter(isClaude) + usable.filter({ !isClaude($0) }) {
            let provider = p.label.lowercased().contains("claude") ? "Claude" : p.label
            for m in p.models where !seen.contains(m.id) {
                seen.insert(m.id)
                out.append(.init(id: m.id, label: m.label, provider: provider,
                                 supportsFast: m.supportsFastMode ?? TurnModelOptionsPayload.claudeModelSupportsFastMode(m.id),
                                 agents: m.agents ?? [], selects: m.options ?? [],
                                 chatGptSharing: p.subscriptionSharing == true,
                                 authEmail: p.authEmail))
            }
        }
        return out
    }
}

enum MobileEffort: String, CaseIterable, Identifiable {
    case low, medium, high, xhigh, max
    var id: String { rawValue }
    var title: String {
        switch self {
        case .low: "Low"
        case .medium: "Medium"
        case .high: "High"
        case .xhigh: "Extra High"
        case .max: "Max"
        }
    }
}

/// Popover modèle de T3 sur téléphone (254 x 527) : rail + liste en haut, "Reasoning" dessous, "Permissions" en pied.
struct MobileModelPicker: View {
    @Environment(\.colorScheme) private var scheme
    let models: [MobileModelOption]
    @Binding var model: String?
    /// Modèle du thread ou du provider par défaut, coché tant que rien n'est choisi.
    var fallbackModel: String?
    @Binding var effort: String
    @Binding var permission: String
    let permissionLabel: String
    let onClose: () -> Void

    @AppStorage("fondation.mobile.favoriteModels") private var favoritesRaw = ""
    @State private var query = ""
    @State private var providerFilter: String?
    @State private var favoritesOnly = false
    @State private var showMore = false
    @State private var showPermissions = false
    @FocusState private var searchFocused: Bool

    private var line: Color { T3.fg(scheme).opacity(0.07) }
    private var favorites: Set<String> { Set(favoritesRaw.split(separator: ",").map(String.init)) }
    private var current: MobileModelOption? {
        models.first { $0.id == model } ?? models.first { $0.id == fallbackModel } ?? models.first
    }
    private var effortValue: MobileEffort { MobileEffort(rawValue: effort) ?? .medium }

    private var providers: [String] {
        var seen: [String] = []
        for m in models where !seen.contains(m.provider) { seen.append(m.provider) }
        return seen
    }

    private var selectedProvider: String { providerFilter ?? current?.provider ?? providers.first ?? "Claude" }

    private var filtered: [MobileModelOption] {
        let q = query.trimmingCharacters(in: .whitespaces)
        if !q.isEmpty { return models.filter { $0.label.localizedCaseInsensitiveContains(q) } }
        if favoritesOnly { return models.filter { favorites.contains($0.id) } }
        return models.filter { $0.provider == selectedProvider }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                rail
                list
            }
            .frame(height: 224)
            Rectangle().fill(line).frame(height: 1)
            reasoning
            footer
        }
        .frame(width: 252)
        .background(scheme == .dark ? T3.hex(0x161616) : T3.hex(0xFFFFFF))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(T3.fg(scheme).opacity(0.1), lineWidth: 1))
        .shadow(color: .black.opacity(0.5), radius: 20, y: 8)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Model picker")
    }

    private var rail: some View {
        VStack(spacing: 4) {
            railButton(label: "Favorites", selected: favoritesOnly) {
                T3Icon(name: .star, size: 20, color: T3.fg(scheme), filled: true)
            } action: { favoritesOnly = true; providerFilter = nil }
            Rectangle().fill(line).frame(width: 36, height: 1)
            ForEach(providers, id: \.self) { p in
                railButton(label: p, selected: !favoritesOnly && p == selectedProvider) {
                    MobileProviderLogo(provider: p, size: 20)
                } action: { favoritesOnly = false; providerFilter = p; showMore = false }
            }
            Spacer(minLength: 0)
        }
        .padding(.top, 4)
        .frame(width: 44)
        .overlay(alignment: .trailing) { Rectangle().fill(line).frame(width: 1) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Providers")
    }

    private func railButton<C: View>(label: String, selected: Bool, @ViewBuilder icon: () -> C,
                                     action: @escaping () -> Void) -> some View {
        Button(action: action) { icon().frame(width: 36, height: 36).contentShape(Rectangle()) }
            .buttonStyle(.plain)
            .frame(width: 44)
            .overlay(alignment: .trailing) {
                if selected { Capsule().fill(T3.hex(0xE879F9)).frame(width: 3, height: 20).padding(.trailing, 4) }
            }
            .accessibilityLabel(label)
            .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                T3Icon(name: .search, size: 14, color: T3.fgMuted(scheme).opacity(0.7))
                TextField("", text: $query, prompt: Text("Search models...").foregroundColor(T3.fgMuted(scheme)))
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .foregroundStyle(T3.fg(scheme))
                    .focused($searchFocused)
                    .accessibilityLabel("Search models")
            }
            .frame(height: 26)
            .padding(.bottom, 4)
            .overlay(alignment: .bottom) { Rectangle().fill(T3.fg(scheme).opacity(0.25)).frame(height: 1) }
            .padding(.horizontal, 12)
            .padding(.top, 9)
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    let all = filtered
                    let visible = (query.isEmpty && !showMore) ? Array(all.prefix(1)) : all
                    if all.isEmpty {
                        Text(favoritesOnly ? "No favorite models" : "No models found.")
                            .font(.system(size: 13)).foregroundStyle(T3.fgMuted(scheme))
                            .padding(8)
                    }
                    ForEach(visible) { m in modelRow(m) }
                    if query.isEmpty && all.count > 1 {
                        Button { showMore.toggle() } label: {
                            Text(showMore ? "Show less" : "Show more")
                                .font(.system(size: 14))
                                .foregroundStyle(T3.fgMuted(scheme))
                                .padding(.horizontal, 8)
                                .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 10)
            }
            .scrollIndicators(.never)
        }
    }

    private func modelRow(_ m: MobileModelOption) -> some View {
        let selected = m.id == current?.id
        let fav = favorites.contains(m.id)
        return HStack(spacing: 8) {
            Button {
                model = m.id
                onClose()
            } label: {
                HStack(spacing: 8) {
                    MobileProviderLogo(provider: m.provider, size: 16)
                    Text(m.label).font(.system(size: 14)).foregroundStyle(T3.fg(scheme)).lineLimit(1)
                        .minimumScaleFactor(0.8)
                    if selected { T3Icon(name: .check, size: 14, color: T3.fgMuted(scheme)) }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(m.label), \(m.provider)")
            .accessibilityAddTraits(selected ? .isSelected : [])
            Button {
                var f = favorites
                if fav { f.remove(m.id) } else { f.insert(m.id) }
                favoritesRaw = f.sorted().joined(separator: ",")
            } label: {
                T3Icon(name: .star, size: 13, color: T3.fgMuted(scheme), filled: fav).frame(width: 28, height: 28)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(fav ? "Remove from favorites" : "Add to favorites")
        }
        .padding(.leading, 8)
        .frame(height: 36)
        .background(selected ? T3.fg(scheme).opacity(0.09) : .clear)
        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
    }

    private var reasoning: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text("Reasoning").font(.system(size: 14)).foregroundStyle(T3.fgMuted(scheme))
                Spacer()
                Text(current?.shortLabel ?? "").font(.system(size: 12)).foregroundStyle(T3.fgMuted(scheme))
            }
            .frame(height: 33)
            .overlay(alignment: .bottom) { Rectangle().fill(line).frame(height: 1) }
            .padding(.horizontal, 12)
            .padding(.top, 9)
            VStack(spacing: 2) {
                ForEach(MobileEffort.allCases) { e in
                    Button { effort = e.rawValue } label: {
                        HStack {
                            Text(e.title).font(.system(size: 14)).foregroundStyle(T3.fg(scheme))
                            Spacer()
                            if e == effortValue { T3Icon(name: .check, size: 14, color: T3.fg(scheme)) }
                        }
                        .padding(.horizontal, 8)
                        .frame(height: 32)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(e == .medium ? "\(e.title) Default" : e.title)
                    .accessibilityAddTraits(e == effortValue ? .isSelected : [])
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 10)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Reasoning")
        }
    }

    private var footer: some View {
        HStack {
            Spacer()
            Menu {
                Picker("Permissions", selection: $permission) {
                    Text("Supervised").tag("supervised")
                    Text("Auto-accept edits").tag("auto_accept_edits")
                    Text("Full access").tag("full_access")
                }
            } label: {
                HStack(spacing: 6) {
                    T3Icon(name: .shieldOff, size: 13, color: T3.fgMuted(scheme))
                    Text(permissionLabel).font(.system(size: 12))
                    T3Icon(name: .chevronUp, size: 11, color: T3.fgMuted(scheme))
                }
                .foregroundStyle(T3.fgMuted(scheme))
                .padding(.horizontal, 8)
                .frame(height: 28)
            }
            .accessibilityLabel("Permissions: \(permissionLabel)")
        }
        .padding(.horizontal, 12)
        .frame(height: 44)
        .overlay(alignment: .top) { Rectangle().fill(line).frame(height: 1) }
    }
}

/// Logo provider : Claude (étoile orange), OpenAI / Codex, sinon monogramme.
struct MobileProviderLogo: View {
    @Environment(\.colorScheme) private var scheme
    let provider: String
    var size: CGFloat = 16
    var body: some View {
        let p = provider.lowercased()
        if p.contains("claude") || p.contains("anthropic") {
            T3Icon(name: .claude, size: size)
        } else if p.contains("codex") || p.contains("openai") || p.contains("gpt") {
            T3Icon(name: .openai, size: size, color: T3.fg(scheme))
        } else if MobileAcpLogo.matches(p) {
            MobileAcpLogo(size: size)
        } else {
            Text(String(provider.prefix(1)).uppercased())
                .font(.system(size: size * 0.6, weight: .bold))
                .foregroundStyle(T3.fg(scheme))
                .frame(width: size, height: size)
                .background(T3.pill(scheme))
                .clipShape(RoundedRectangle(cornerRadius: size * 0.25, style: .continuous))
        }
    }
}

// MARK: - 3. Dictée et pilule d'erreur

/// Codes d'erreur de la dictée T3 (useEnvironmentSpeechInput) et libellés courts de la pilule.
enum MobileVoiceError: String {
    case microphoneBlocked = "microphone-blocked"
    case unavailable
    case startFailed = "start-failed"
    case interrupted
    case transcriptionFailed = "transcription-failed"
    case noSpeech = "no-speech"
    case microphoneFailed = "microphone-failed"

    var shortLabel: String {
        switch self {
        case .microphoneBlocked: "Mic blocked"
        case .unavailable: "Voice input unavailable"
        case .startFailed: "Couldn’t start"
        case .interrupted: "Recording interrupted"
        case .transcriptionFailed: "Transcription failed"
        case .noSpeech: "No speech heard"
        case .microphoneFailed: "Mic failed"
        }
    }

    /// Action T3 : "Settings" (Open voice settings), "Retry" (Retry transcription) ou "Record again".
    var action: (label: String, text: String) {
        switch self {
        case .microphoneBlocked, .unavailable: ("Open voice settings", "Settings")
        case .transcriptionFailed: ("Retry transcription", "Retry")
        default: ("Record again", "Record again")
        }
    }
}

@MainActor
@Observable
final class MobileDictation {
    /// Une seule dictée pour toute l'app (T3 GlobalVoiceInputControl, MobileSettingsGlobalVoice.swift).
    static let shared = MobileDictation()
    /// Reconnaissance Speech disponible sur cet appareil.
    static var speechAvailable: Bool { SFSpeechRecognizer()?.isAvailable ?? false }
    private(set) var recording = false
    /// Autorisations et moteur en cours de préparation (T3 phase "preparing" : "Preparing voice input").
    private(set) var preparing = false
    var error: MobileVoiceError?
    @ObservationIgnored private var engine: AVAudioEngine?
    @ObservationIgnored private var request: SFSpeechAudioBufferRecognitionRequest?
    @ObservationIgnored private var task: SFSpeechRecognitionTask?
    @ObservationIgnored private var onText: ((String) -> Void)?
    @ObservationIgnored private var heardSomething = false

    init() {
        if let raw = ProcessInfo.processInfo.environment["FONDATION_VOICE_ERROR"] ?? UserDefaults.standard.string(forKey: "FONDATION_VOICE_ERROR") {
            error = MobileVoiceError(rawValue: raw)
        }
        #if DEBUG
        // Preuve de l'état "Preparing voice input" sans demander d'autorisation au simulateur.
        if (UserDefaults.standard.string(forKey: "FONDATION_VOICE_PREPARING") ?? ProcessInfo.processInfo.environment["FONDATION_VOICE_PREPARING"]) == "1" { preparing = true }
        #endif
    }

    func toggle(onText: @escaping (String) -> Void) {
        if recording { stop() } else { start(onText: onText) }
    }

    func start(onText: @escaping (String) -> Void) {
        error = nil
        self.onText = onText
        preparing = true
        Task {
            defer { preparing = false }
            // Les rappels Speech / AVAudio arrivent hors du fil principal : passer par des fonctions non isolées.
            let status = await mobileSpeechAuthorization()
            guard status == .authorized else { error = .microphoneBlocked; return }
            guard await AVAudioApplication.requestRecordPermission() else { error = .microphoneBlocked; return }
            begin()
        }
    }

    private func begin() {
        guard let recognizer = SFSpeechRecognizer(), recognizer.isAvailable else { error = .unavailable; return }
        let engine = AVAudioEngine()
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .measurement, options: .duckOthers)
            try session.setActive(true, options: .notifyOthersOnDeactivation)
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0 else { error = .microphoneFailed; return }
            mobileInstallTap(input, format: format, request: req)
            engine.prepare()
            try engine.start()
        } catch {
            self.error = .startFailed
            return
        }
        self.engine = engine
        request = req
        heardSomething = false
        recording = true
        task = mobileRecognitionTask(recognizer, request: req) { [weak self] text, isFinal, failed in
            guard let self else { return }
            if let text {
                self.heardSomething = true
                if isFinal { self.onText?(text) }
            }
            if failed, self.recording { self.finish(failed: true) }
        }
    }

    func stop() {
        request?.endAudio()
        finish(failed: false)
    }

    /// T3 "Cancel dictation" (appui long ou action d'accessibilité) : arrête sans insérer le texte.
    func cancel() {
        onText = nil
        task?.cancel()
        task = nil
        request?.endAudio()
        finish(failed: false)
        preparing = false
    }

    private func finish(failed: Bool) {
        engine?.stop()
        engine?.inputNode.removeTap(onBus: 0)
        engine = nil
        recording = false
        if failed { error = heardSomething ? .transcriptionFailed : .noSpeech }
        request = nil
    }

    func dismissError() { error = nil }

    func retry() {
        guard let onText else { error = nil; return }
        start(onText: onText)
    }
}

private func mobileSpeechAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
    await withCheckedContinuation { c in SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) } }
}

private func mobileInstallTap(_ input: AVAudioInputNode, format: AVAudioFormat, request: SFSpeechAudioBufferRecognitionRequest) {
    nonisolated(unsafe) let req = request
    input.installTap(onBus: 0, bufferSize: 1024, format: format) { buf, _ in req.append(buf) }
}

private func mobileRecognitionTask(_ recognizer: SFSpeechRecognizer, request: SFSpeechAudioBufferRecognitionRequest,
                                   onResult: @escaping @MainActor (String?, Bool, Bool) -> Void) -> SFSpeechRecognitionTask {
    recognizer.recognitionTask(with: request) { result, err in
        let text = result?.bestTranscription.formattedString
        let isFinal = result?.isFinal ?? false
        let failed = err != nil
        Task { @MainActor in onResult(text, isFinal, failed) }
    }
}

/// Pilule d'erreur T3 (data-slot voice-input-pill, variante error) : libellé court, action, Dismiss.
struct MobileVoiceErrorPill: View {
    @Environment(\.colorScheme) private var scheme
    let error: MobileVoiceError
    let onAction: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        let red = T3.hex(0xF87171)
        HStack(spacing: 6) {
            Text(error.shortLabel)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(red)
                .lineLimit(1)
                .padding(.leading, 8)
            Button(action: onAction) {
                Text(error.action.text)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(red)
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(red.opacity(0.12))
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(error.action.label)
            Button(action: onDismiss) {
                T3Icon(name: .x, size: 12, color: red).frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss voice input error")
        }
        .padding(2)
        .background(red.opacity(0.06))
        .clipShape(Capsule())
        .overlay(Capsule().stroke(red.opacity(0.24), lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Voice input failed")
    }
}

/// Sélecteur de fichiers iOS (T3 "Attach files") : UIDocumentPickerViewController, plusieurs fichiers, copie locale.
struct MobileDocumentPicker: UIViewControllerRepresentable {
    let onPick: ([URL]) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let vc = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        vc.allowsMultipleSelection = true
        vc.delegate = context.coordinator
        return vc
    }

    func updateUIViewController(_ vc: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: ([URL]) -> Void
        init(onPick: @escaping ([URL]) -> Void) { self.onPick = onPick }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { onPick(urls) }
    }
}

/// Appareil photo (ComposerCamera.tsx "Take Photo") : UIImagePickerController plein écran, image JPEG.
struct MobileCameraPicker: UIViewControllerRepresentable {
    let onCapture: (Data) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let vc = UIImagePickerController()
        vc.sourceType = .camera
        vc.delegate = context.coordinator
        return vc
    }

    func updateUIViewController(_ vc: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onCapture: onCapture, dismiss: { dismiss() }) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let onCapture: (Data) -> Void
        let dismiss: () -> Void
        init(onCapture: @escaping (Data) -> Void, dismiss: @escaping () -> Void) { self.onCapture = onCapture; self.dismiss = dismiss }
        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let image = info[.originalImage] as? UIImage, let data = image.jpegData(compressionQuality: 0.85) { onCapture(data) }
            dismiss()
        }
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { dismiss() }
    }
}

/// Feuille native "Thread settings" de l'app iOS T3 (ThreadSettingsSheet.tsx, capture w4-t3-paired-modelmenu.png) :
/// sections par fournisseur (modèle, badge Default, coche, étoile favori), Options (Reasoning, Ultracode,
/// Fast Mode, Runtime), Catalog (Manage hidden models), recherche "Find a model" en bas.
/// Les choix ne s'appliquent qu'au "Done" ; la croix les abandonne.
struct MobileThreadSettingsSheet: View {
    let models: [MobileModelOption]
    @Binding var model: String?
    var fallbackModel: String?
    @Binding var effort: String
    @Binding var permission: String
    /// Composer text: "ultrathink" in it controls Claude's reasoning (T3 promptTraits.ultrathinkInBodyText).
    var promptText: String = ""
    /// [threads-B2] T3 RefreshControl : rafraîchit le catalogue, renvoie l'erreur (« Could not refresh models »).
    var onRefresh: (() async -> String?)? = nil
    @State private var ultrathinkAlert = false
    @State private var b2Alert: (title: String, message: String)?

    static func reasoningFromPrompt(_ text: String, provider: String?) -> Bool {
        guard let p = provider?.lowercased(), p.contains("claude") else { return false }
        return text.range(of: "ultrathink", options: .caseInsensitive) != nil
    }

    @Environment(\.dismiss) private var dismiss
    @AppStorage("fondation.mobile.favoriteModels") private var favoritesRaw = ""
    @AppStorage("fondation.mobile.hiddenModels") private var hiddenRaw = ""
    @AppStorage("fondation.mobile.ultracode") private var ultracode = false
    @AppStorage("fondation.mobile.fastMode") private var fastMode = false
    @AppStorage("fondation.mobile.thinking") private var thinking = true
    @AppStorage("fondation.mobile.agent") private var agentPick = ""
    @State private var draftModel: String?
    @State private var draftEffort = "medium"
    @State private var draftPermission = "full_access"
    @State private var manageHidden = false
    @State private var didAppear = false
    @State private var query = ""
    @State private var collapsed: Set<String> = []
    @State private var favoritesOnly = false
    @State private var showLegacy = false
    @State private var providerFilter: String?
    @FocusState private var searchFocused: Bool

    private var favorites: Set<String> { Set(favoritesRaw.split(separator: ",").map(String.init)) }
    private var hidden: Set<String> { Set(hiddenRaw.split(separator: ",").map(String.init)) }
    private var selected: String? { draftModel ?? fallbackModel ?? models.first?.id }
    private var selectedOption: MobileModelOption? { models.first { $0.id == selected } }

    private var providers: [String] {
        var seen: [String] = []
        for m in models where !seen.contains(m.provider) { seen.append(m.provider) }
        return seen
    }

    /// thread-settings-sheet-state.ts : un modèle "legacy" reste masqué sauf s'il est affiché, favori,
    /// ou si "Show legacy models" / "Manage hidden models" est actif. Le démon ne donne pas isLegacy :
    /// un modèle est legacy quand la même famille (libellé sans numéros) a une version plus récente.
    private var legacyIds: Set<String> {
        func split(_ label: String) -> (String, [Int]) {
            var family: [String] = []
            var version: [Int] = []
            for w in label.split(separator: " ") {
                let parts = w.split(separator: ".").map { Int($0) }
                if !parts.isEmpty, parts.allSatisfy({ $0 != nil }) { version += parts.compactMap { $0 } }
                else { family.append(String(w)) }
            }
            return (family.joined(separator: " ").lowercased(), version)
        }
        var best: [String: [Int]] = [:]
        let keyed = models.map { m -> (MobileModelOption, String, [Int]) in
            let (f, v) = split(m.label)
            return (m, m.provider + "|" + f, v)
        }
        for (_, k, v) in keyed where !v.isEmpty {
            if let b = best[k] { if !v.lexicographicallyPrecedes(b) { best[k] = v } } else { best[k] = v }
        }
        return Set(keyed.compactMap { m, k, v in
            guard !v.isEmpty, let b = best[k], v.lexicographicallyPrecedes(b) else { return nil }
            return m.id
        })
    }

    private var hasLegacyModels: Bool { !legacyIds.isEmpty }

    private var isUnfiltered: Bool {
        !favoritesOnly && providerFilter == nil && query.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private func visible(_ provider: String) -> [MobileModelOption] {
        let q = query.trimmingCharacters(in: .whitespaces)
        let legacy = legacyIds
        return models.filter { m in
            m.provider == provider
                && (providerFilter == nil || providerFilter == provider)
                && (q.isEmpty || m.label.localizedCaseInsensitiveContains(q) || provider.localizedCaseInsensitiveContains(q))
                && (manageHidden || !hidden.contains(m.id) || m.id == selected)
                && (!favoritesOnly || favorites.contains(m.id))
                && (manageHidden || showLegacy || !legacy.contains(m.id) || m.id == selected || favorites.contains(m.id))
        }
    }

    private var favoriteModels: [MobileModelOption] {
        isUnfiltered ? models.filter { favorites.contains($0.id) } : []
    }

    var body: some View {
        NavigationStack {
            List {
                if !favoriteModels.isEmpty {
                    Section {
                        if !collapsed.contains("__favorites") {
                            ForEach(favoriteModels) { m in modelRow(m, showProvider: true) }
                        }
                    } header: {
                        sectionHeader(key: "__favorites", count: favoriteModels.count) {
                            Image(systemName: "star.fill").font(.system(size: 14)).foregroundStyle(T3M.muted)
                            Text("Favorites").font(.system(size: 15)).foregroundStyle(T3M.muted)
                        }
                    }
                }
                // [threads-B2] T3 ThreadSettingsSheet.tsx 1259-1270 : liste vide.
                if favoriteModels.isEmpty && providers.allSatisfy({ visible($0).isEmpty }) {
                    Section {
                        Text(favoritesOnly && providerFilter == nil && query.trimmingCharacters(in: .whitespaces).isEmpty
                             ? "No favorite models"
                             : !isUnfiltered ? "No matching models" : "No available models")
                            .font(.system(size: 14)).foregroundStyle(T3M.muted)
                            .frame(maxWidth: .infinity).padding(.vertical, 40)
                    }
                    .listRowBackground(Color.clear)
                }
                ForEach(providers, id: \.self) { p in
                    let rows = visible(p)
                    if !rows.isEmpty {
                        Section {
                            if !collapsed.contains(p) {
                                ForEach(rows) { m in modelRow(m) }
                            }
                        } header: {
                            sectionHeader(key: p, count: rows.count, name: p) {
                                MobileProviderLogo(provider: p, size: 18)
                                Text(p).font(.system(size: 15)).foregroundStyle(T3M.muted)
                            }
                        }
                    }
                }
                // [threads-A] T3 ThreadSettingsSheet : ChatGptSharingStatus above Options for the selected provider.
                if let opt = selectedOption, opt.chatGptSharing {
                    Section { MobileThreadAChatGptSharing(email: opt.authEmail) }
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                }
                Section {
                    // [ios-threads] T3 ThreadSettingsSheet : "ultrathink" dans le texte du prompt (Claude) fixe le
                    // raisonnement ; l'option affiche "Reasoning controlled by prompt" au lieu de s'ouvrir.
                    if Self.reasoningFromPrompt(promptText, provider: models.first { $0.id == selected }?.provider) {
                        Button { ultrathinkAlert = true } label: {
                            LabeledContent("Reasoning", value: MobileEffort(rawValue: draftEffort)?.title ?? "Medium")
                        }
                        .foregroundStyle(T3M.fg)
                        .alert("Reasoning controlled by prompt", isPresented: $ultrathinkAlert) {
                            Button("OK", role: .cancel) {}
                        } message: {
                            Text("Your prompt contains \"ultrathink\" in the text. Remove it to change this option.")
                        }
                    } else {
                    NavigationLink {
                        MobileSettingsChoiceList(title: "Reasoning", options: MobileEffort.allCases.map { ($0.rawValue, $0.title) },
                                                 selection: $draftEffort)
                    } label: {
                        LabeledContent("Reasoning", value: MobileEffort(rawValue: draftEffort)?.title ?? "Medium")
                    }
                    }
                    // ThreadSettingsSheet.tsx : descripteur booléen "Thinking" (SwitchRow), Claude et Cursor seulement.
                    if TurnModelOptionsPayload.supportsThinking(providerName: models.first { $0.id == selected }?.provider) {
                        Toggle("Thinking", isOn: $thinking).toggleStyle(.mobileRow)
                    }
                    Toggle("Ultracode", isOn: $ultracode).toggleStyle(.mobileRow)
                    // Descripteurs du modèle choisi (ThreadSettingsSheet.tsx) : Fast Mode et Agent seulement s'il les a.
                    if selectedOption?.supportsFast == true {
                        Toggle("Fast Mode", isOn: $fastMode).toggleStyle(.mobileRow)
                    }
                    if let agents = selectedOption?.agents, !agents.isEmpty {
                        NavigationLink {
                            MobileSettingsChoiceList(title: "Agent", options: agents.map { ($0, $0.capitalized) },
                                                     selection: Binding(get: { agents.contains(agentPick) ? agentPick : agents[0] },
                                                                        set: { agentPick = $0 }))
                        } label: {
                            LabeledContent("Agent", value: (agents.contains(agentPick) ? agentPick : agents[0]).capitalized)
                        }
                    }
                    // [wave19] T3 ThreadSettingsSheet : descripteurs select génériques du modèle (écran de choix titré
                    // par le libellé, « Option » sans libellé).
                    MobileWave19ModelSelectRows(descriptors: selectedOption?.selects ?? [])
                    NavigationLink {
                        MobileSettingsChoiceList(title: "Runtime",
                                                 options: [("supervised", "Supervised"), ("auto_accept_edits", "Auto-accept edits"),
                                                           ("full_access", "Full access")],
                                                 selection: $draftPermission)
                    } label: {
                        LabeledContent("Runtime", value: runtimeLabel)
                    }
                } header: {
                    Text("Options").textCase(nil)
                }
                Section {
                    Toggle("Manage hidden models", isOn: $manageHidden).toggleStyle(.mobileRow)
                } header: {
                    Text("Catalog").textCase(nil)
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(T3M.screen)
            .tint(T3M.primary)
            .navigationTitle("Thread settings")
            .navigationBarTitleDisplayMode(.inline)
            .refreshable {
                if let onRefresh, let err = await onRefresh() { b2Alert = ("Could not refresh models", err) }
            }
            .alert(b2Alert?.title ?? "", isPresented: Binding(get: { b2Alert != nil }, set: { if !$0 { b2Alert = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(b2Alert?.message ?? "") }
            // ThreadSettingsSheet.tsx : barre du bas = bouton filtres rond + champ "Find a model".
            .safeAreaInset(edge: .bottom, spacing: 0) { bottomBar }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { dismiss() } label: { Image(systemName: "xmark").foregroundStyle(T3M.fg) }
                        .accessibilityLabel("Cancel thread settings")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        // [threads-B2] T3 canCommitPendingModel : un modèle masqué ne s'applique pas.
                        if let d = draftModel, d != model, hidden.contains(d) || !models.contains(where: { $0.id == d }) {
                            b2Alert = ("Model unavailable", "Set up this provider on web or desktop, or select another model.")
                            return
                        }
                        model = draftModel
                        effort = draftEffort
                        permission = draftPermission
                        dismiss()
                    } label: { Image(systemName: "checkmark") }
                        .buttonStyle(.borderedProminent)
                        .tint(T3M.fg)
                        .foregroundStyle(T3M.screen)
                        .accessibilityLabel("Done")
                }
            }
        }
        .presentationDragIndicator(.visible)
        .preferredColorScheme(.dark)
        .onAppear {
            // [threads-B] onAppear runs again when the sheet redraws: initialize once, or every
            // collapse tap was reset at once (provider groups never opened or closed).
            guard !didAppear else { return }
            didAppear = true
            draftModel = model
            draftEffort = effort
            draftPermission = permission
            // ThreadSettingsSheet.tsx PRIMARY_PROVIDER_DRIVERS : Claude, Codex, Antigravity ouverts par défaut ;
            // les autres fournisseurs restent repliés sauf s'ils contiennent le modèle choisi.
            let sel = selected
            collapsed = Set(providers.filter { p in
                let k = p.lowercased()
                let primary = k.contains("claude") || k.contains("codex") || k.contains("antigravity")
                return !primary && !models.contains { $0.provider == p && $0.id == sel }
            })
        }
    }

    private func sectionHeader<L: View>(key: String, count: Int, name: String = "Favorites",
                                        @ViewBuilder label: () -> L) -> some View {
        Button {
            withAnimation(.snappy(duration: 0.2)) {
                if collapsed.contains(key) { collapsed.remove(key) } else { collapsed.insert(key) }
            }
        } label: {
            HStack(spacing: 8) {
                label()
                Spacer()
                Image(systemName: "chevron.up").font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(T3M.muted)
                    .rotationEffect(.degrees(collapsed.contains(key) ? 180 : 0))
            }
            .textCase(nil)
            // [threads-B] The whole header row toggles (T3 ProviderHeader Pressable): with a plain button the
            // Spacer took no taps, so a tap in the middle of the row did nothing.
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(name), \(count) model\(count == 1 ? "" : "s")")
    }

    private var bottomBar: some View {
        HStack(spacing: 12) {
            Menu {
                Toggle("Favorites only", isOn: $favoritesOnly)
                Picker("Provider", selection: $providerFilter) {
                    Text("All providers").tag(String?.none)
                    ForEach(providers, id: \.self) { p in Text(p).tag(String?.some(p)) }
                }
                .pickerStyle(.menu)
                if hasLegacyModels {
                    Toggle("Show legacy models", isOn: $showLegacy)
                }
            } label: {
                Image(systemName: "line.3.horizontal.decrease")
                    .font(.system(size: 19, weight: .medium))
                    .foregroundStyle(favoritesOnly || providerFilter != nil || showLegacy ? T3M.primary : T3M.fg)
                    .frame(width: 48, height: 48)
                    .background(T3.hex(0x2A2A2A), in: Circle())
                    .overlay(Circle().stroke(T3.hex(0x3A3A3A), lineWidth: 0.5))
            }
            .accessibilityLabel("Model filters")
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").font(.system(size: 17, weight: .medium)).foregroundStyle(T3M.fg)
                TextField("", text: $query, prompt: Text("Find a model").foregroundStyle(T3M.muted))
                    .font(.system(size: 17))
                    .foregroundStyle(T3M.fg)
                    .focused($searchFocused)
                    .submitLabel(.search)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .accessibilityLabel("Find a model")
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(T3M.muted)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear model search")
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 48)
            .background(T3.hex(0x2A2A2A), in: Capsule())
            .overlay(Capsule().stroke(T3.hex(0x3A3A3A), lineWidth: 0.5))
        }
        .padding(.horizontal, 28)
        .padding(.top, 8)
        .padding(.bottom, 6)
    }

    private var runtimeLabel: String {
        switch draftPermission {
        case "supervised": "Supervised"
        case "auto_accept_edits": "Auto-accept edits"
        default: "Full access"
        }
    }

    private func modelRow(_ m: MobileModelOption, showProvider: Bool = false) -> some View {
        let isSelected = m.id == selected
        let isFavorite = favorites.contains(m.id)
        return HStack(spacing: 10) {
            Button { draftModel = m.id } label: {
                HStack(spacing: 8) {
                    if showProvider { MobileProviderLogo(provider: m.provider, size: 16) }
                    Text(m.label).font(.system(size: 17)).foregroundStyle(T3M.fg)
                    if hidden.contains(m.id) { Text("Hidden").font(.system(size: 12)).foregroundStyle(T3M.muted) }
                    if m.id == fallbackModel {
                        Text("Default").font(.system(size: 12, weight: .semibold)).foregroundStyle(T3M.muted)
                            .padding(.horizontal, 6).padding(.vertical, 3)
                            .background(T3M.screen, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    Spacer(minLength: 4)
                    if isSelected { Image(systemName: "checkmark").font(.system(size: 16, weight: .semibold)).foregroundStyle(T3M.fg) }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(m.label)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            // [threads-B] T3 ThreadSettingsRows.shared.tsx ModelRow : en mode "Manage hidden models", l'oeil
            // (Show model / Hide model) s'ajoute avant l'étoile, qui reste.
            if manageHidden {
                let isHidden = hidden.contains(m.id)
                Button { toggle(&hiddenRaw, m.id) } label: {
                    Image(systemName: isHidden ? "eye.slash" : "eye").font(.system(size: 17))
                        .foregroundStyle(isHidden ? T3M.muted : T3M.fg)
                        .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isHidden ? "Show model: \(m.provider), \(m.label)" : "Hide model: \(m.provider), \(m.label)")
            }
            Button { toggle(&favoritesRaw, m.id) } label: {
                Image(systemName: isFavorite ? "star.fill" : "star").font(.system(size: 17)).foregroundStyle(T3M.muted)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isFavorite ? "Remove from favorites: \(m.provider), \(m.label)" : "Add to favorites: \(m.provider), \(m.label)")
            .accessibilityAddTraits(isFavorite ? .isSelected : [])
        }
        .listRowBackground(T3M.groupedCard)
    }

    private func toggle(_ raw: inout String, _ id: String) {
        var set = raw.split(separator: ",").map(String.init)
        if let i = set.firstIndex(of: id) { set.remove(at: i) } else { set.append(id) }
        raw = set.joined(separator: ",")
    }
}

/// Écran de choix poussé (Reasoning, Runtime) : liste groupée, coche sur la valeur, retour automatique.
struct MobileSettingsChoiceList: View {
    let title: String
    let options: [(String, String)]
    @Binding var selection: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            ForEach(options, id: \.0) { value, label in
                Button {
                    selection = value
                    dismiss()
                } label: {
                    HStack {
                        Text(label).foregroundStyle(T3M.fg)
                        Spacer()
                        if selection == value { Image(systemName: "checkmark").foregroundStyle(T3M.fg) }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(label)
                .accessibilityAddTraits(selection == value ? .isSelected : [])
                .listRowBackground(T3M.groupedCard)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(T3M.screen)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}
