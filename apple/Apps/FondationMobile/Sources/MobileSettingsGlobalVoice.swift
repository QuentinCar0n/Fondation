import SwiftUI
import UIKit
import FondationKit

// Contrôle global de dictée (T3 iOS GlobalVoiceInputControl.tsx, ComposerDictationControl.tsx) :
// - La dictée (MobileDictation.shared, framework Speech) survit à la sortie de l'écran du brouillon. Le texte
//   reconnu va au brouillon d'origine (`pending`, repris quand l'écran revient).
// - Pastille de bord d'écran tant que le brouillon dicté n'est pas visible : niveau (appui = retour au brouillon,
//   libellé = titre du brouillon) et « Stop voice input », roue pendant la préparation, ou en cas d'erreur
//   « Dismiss voice input error », libellé d'erreur et « Retry dictation » (ou « Open microphone settings »).
// - Bouton « Voice » (engrenage) à la place du micro quand la dictée n'est pas disponible après une erreur :
//   ouvre Settings > Voice.

@Observable
@MainActor
final class MSGlobalVoice {
    static let shared = MSGlobalVoice()
    /// Brouillon qui reçoit la dictée en cours : id de thread ou `draft:<projet>`.
    var ownerKey: String?
    var label: String?
    var visibleOwners: Set<String> = []
    var pending: [String: String] = [:]
    /// Texte partiel de la dictée en cours, par brouillon (affiché dans le champ, remplacé par le final).
    var live: [String: String] = [:]
    /// Change à chaque texte partiel ou final : un seul `onChange` dans le brouillon applique les deux dans l'ordre.
    var revision = 0

    init() {
        #if DEBUG
        // Preuve de la pastille d'erreur sans micro réel : propriétaire et titre du brouillon injectés.
        let env = ProcessInfo.processInfo.environment
        ownerKey = env["FONDATION_VOICE_OWNER"] ?? UserDefaults.standard.string(forKey: "FONDATION_VOICE_OWNER")
        label = env["FONDATION_VOICE_LABEL"] ?? UserDefaults.standard.string(forKey: "FONDATION_VOICE_LABEL")
        #endif
    }

    /// Démarre (ou arrête) la dictée pour le brouillon `key`.
    func toggle(key: String, label: String) {
        let d = MobileDictation.shared
        if d.recording { d.stop(); return }
        ownerKey = key
        self.label = label
        d.start(onText: { [weak self] text in self?.deliver(text) }, onPartial: { [weak self] in self?.setLive($0) })
    }

    func deliver(_ text: String) {
        guard let key = ownerKey else { return }
        let prior = pending[key] ?? ""
        pending[key] = prior.isEmpty ? text : prior + " " + text
        live[key] = nil
        revision += 1
    }

    /// Texte d'une dictée récupérée (journal audio) : va au brouillon d'origine, pas au brouillon courant.
    func deliver(_ text: String, to key: String) {
        let prior = pending[key] ?? ""
        pending[key] = prior.isEmpty ? text : prior + " " + text
        revision += 1
    }

    func setLive(_ text: String) {
        guard let key = ownerKey else { return }
        live[key] = text.isEmpty ? nil : text
        revision += 1
    }

    /// Texte dicté en attente pour `key` (retiré).
    func take(_ key: String) -> String? {
        pending.removeValue(forKey: key)
    }

    func retry() {
        let d = MobileDictation.shared
        d.dismissError()
        d.start(onText: { [weak self] text in self?.deliver(text) }, onPartial: { [weak self] in self?.setLive($0) })
    }

    var showsPill: Bool {
        let d = MobileDictation.shared
        guard let ownerKey, d.recording || d.preparing || d.error != nil else { return false }
        return !visibleOwners.contains(ownerKey)
    }

    /// T3 isAvailable : dictée activée dans Settings > Voice et reconnaissance Speech disponible.
    static var isAvailable: Bool {
        let key = "fondation.mobile.dictation"
        let enabled = UserDefaults.standard.object(forKey: key) == nil ? true : UserDefaults.standard.bool(forKey: key)
        return enabled && MobileDictation.speechAvailable
    }
}

/// Ajoute le texte dicté au brouillon visible et marque le brouillon comme affiché. Pendant l'écoute,
/// le texte partiel s'affiche dans le champ après le texte déjà tapé, puis le texte final le remplace.
struct MSGlobalVoiceOwner: ViewModifier {
    let key: String
    @Binding var text: String
    @State private var voice = MSGlobalVoice.shared
    /// Texte du champ sans le partiel (nil hors dictée).
    @State private var base: String?

    func body(content: Content) -> some View {
        content
            .onAppear {
                voice.visibleOwners.insert(key)
                apply()
            }
            .onDisappear {
                voice.visibleOwners.remove(key)
                if let base { text = base; self.base = nil }
            }
            .onChange(of: voice.revision) { _, _ in apply() }
            .onChange(of: voice.pending[key]) { _, v in if v != nil { apply() } }
    }

    private func apply() {
        if let base { text = base }
        if let t = voice.take(key) { text += (text.isEmpty || text.hasSuffix(" ") ? "" : " ") + t }
        if let live = voice.live[key], !live.isEmpty {
            base = text
            text += (text.isEmpty || text.hasSuffix(" ") ? "" : " ") + live
        } else {
            base = nil
        }
    }
}

/// Bouton « Voice » : dictée indisponible après une erreur, ouvre Settings > Voice.
struct MSVoiceSettingsButton: View {
    @Bindable var store: FondationStoreViewModel
    @State private var open = false

    var body: some View {
        Button { open = true } label: {
            Image(systemName: "gearshape").font(.system(size: 17)).foregroundStyle(T3M.muted)
                .frame(width: 36, height: 40).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Voice")
        .sheet(isPresented: $open) {
            NavigationStack { MobileSettingsVoice(store: store) }
                .onDisappear { MobileDictation.shared.dismissError() }
        }
    }
}

/// Pastille de bord d'écran (EdgeDictationPill).
struct MSGlobalVoicePill: View {
    @State private var voice = MSGlobalVoice.shared
    @State private var dictation = MobileDictation.shared
    @State private var pulse = false
    /// Début de l'enregistrement en cours (T3 voiceInputPresentation : « Recording m:ss », puis « Transcribing »).
    @State private var recordingSince: Date?

    private func status(at now: Date) -> String {
        if dictation.recording, let start = recordingSince {
            let s = max(0, Int(now.timeIntervalSince(start)))
            return "Recording \(s / 60):\(String(format: "%02d", s % 60))"
        }
        if dictation.preparing { return recordingSince != nil ? "Transcribing" : "Preparing" }
        return "Recording 0:00"
    }

    var body: some View {
        if voice.showsPill {
            let label = voice.label ?? "Draft"
            HStack(spacing: 4) {
                if let err = dictation.error, err == .noSpeech {
                    Text(err.shortLabel).font(.system(size: 12)).foregroundStyle(T3M.danger).padding(.horizontal, 10)
                    Button { dictation.dismissError() } label: { Image(systemName: "xmark").font(.system(size: 13)).foregroundStyle(T3M.muted).frame(width: 30, height: 30) }
                        .buttonStyle(.plain).accessibilityLabel("Dismiss voice input error")
                } else {
                    Button { if dictation.error != nil { dictation.dismissError() } else { dictation.cancel() } } label: {
                        Image(systemName: "xmark").font(.system(size: 13)).foregroundStyle(T3M.muted).frame(width: 30, height: 30)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(dictation.error != nil ? "Dismiss voice input error" : "Cancel dictation")
                    if let err = dictation.error {
                        Button { openDraft() } label: {
                            Text(err.shortLabel).font(.system(size: 12)).foregroundStyle(T3M.danger).lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.plain).accessibilityLabel(err.shortLabel)
                        let settings = err == .microphoneBlocked
                        if MSGlobalVoice.isAvailable || settings {
                            Button {
                                if settings {
                                    dictation.cancel()
                                    if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) }
                                } else { voice.retry() }
                            } label: { Image(systemName: "mic").font(.system(size: 16)).foregroundStyle(T3M.primary).frame(width: 30, height: 30) }
                                .buttonStyle(.plain)
                                .accessibilityLabel(settings ? "Open microphone settings" : "Retry dictation")
                        }
                    } else {
                        TimelineView(.periodic(from: .now, by: 1)) { ctx in
                            let st = status(at: ctx.date)
                            Button { openDraft() } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "waveform").font(.system(size: 15)).foregroundStyle(T3M.primary)
                                        .symbolEffect(.variableColor.iterative, isActive: dictation.recording)
                                    Text(st).font(.system(size: 12)).monospacedDigit().foregroundStyle(T3M.muted).lineLimit(1)
                                }
                                .padding(.horizontal, 8).frame(height: 30)
                            }
                            .buttonStyle(.plain).accessibilityLabel("\(st), dictating into \(label)")
                        }
                        if dictation.recording {
                            Button { dictation.stop() } label: { Image(systemName: "stop.fill").font(.system(size: 14)).foregroundStyle(T3M.primary).frame(width: 30, height: 30) }
                                .buttonStyle(.plain).accessibilityLabel("Stop voice input")
                        } else {
                            ProgressView().controlSize(.small).frame(width: 30, height: 30).accessibilityLabel("Preparing voice input")
                        }
                    }
                }
            }
            .padding(.leading, 4).padding(.trailing, 6).frame(height: 36)
            .onChange(of: dictation.recording, initial: true) { _, rec in
                if rec { recordingSince = .now } else if !dictation.preparing { recordingSince = nil }
            }
            .onChange(of: dictation.preparing) { _, busy in if !busy && !dictation.recording { recordingSince = nil } }
            .frame(maxWidth: dictation.error != nil ? 280 : nil)
            .background(T3M.card, in: UnevenRoundedRectangle(topLeadingRadius: 18, bottomLeadingRadius: 18))
            .overlay(UnevenRoundedRectangle(topLeadingRadius: 18, bottomLeadingRadius: 18).stroke(T3M.border, lineWidth: 1))
            .shadow(color: .black.opacity(0.1), radius: 6, y: 2)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            .padding(.bottom, 64 + 12)
            .transition(.opacity)
            .accessibilityElement(children: .contain)
        }
    }

    private func openDraft() {
        guard let key = voice.ownerKey, !key.hasPrefix("draft:") else { return }
        NotificationCenter.default.post(name: .mobileOpenThreadFromIssue, object: key)
    }
}
