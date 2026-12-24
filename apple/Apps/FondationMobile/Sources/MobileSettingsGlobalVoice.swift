import SwiftUI
import UIKit
import FondationKit

// Contrôle global de dictée :
// - La dictée (MobileDictation.shared, framework Speech) survit à la sortie de l'écran du brouillon. Le texte
//   reconnu va au brouillon d'origine (`pending`, repris quand l'écran revient).
// - No floating control, ever (owner decision, issue #10). The recording bar shows in the composer that owns
//   the take. Anywhere else the take stops from the mic of any other composer, or from the Live Activity
//   (Dynamic Island, Lock Screen, Notification Center).
// - Bouton « Voice » (engrenage) à la place du micro quand la dictée n'est pas disponible après une erreur :
//   ouvre Settings > Voice.

@Observable
@MainActor
final class MSGlobalVoice {
    static let shared = MSGlobalVoice()
    /// Brouillon qui reçoit la dictée en cours : id de thread ou `draft:<projet>`.
    var ownerKey: String?
    var label: String?
    var pending: [String: [Arrival]] = [:]
    /// Texte partiel de la dictée en cours, par brouillon (affiché dans le champ, remplacé par le final).
    var live: [String: String] = [:]
    /// Change à chaque texte partiel ou final : un seul `onChange` dans le brouillon applique les deux dans l'ordre.
    var revision = 0

    /// Démarre (ou arrête) la dictée pour le brouillon `key`.
    func toggle(key: String, label: String) {
        let d = MobileDictation.shared
        if d.recording { d.stop(); return }
        guard claim(key, label: label, phase: d.session.phase) else { return }
        d.start(onText: { [weak self] text in self?.deliver(text) }, onPartial: { [weak self] in self?.setLive($0) })
    }

    /// The next take writes to `key`. Refused while a take gets ready or becomes text: its words belong to the
    /// draft that started it (#19).
    func claim(_ key: String, label: String, phase: DictationSession.Phase) -> Bool {
        guard phase == .idle else { return false }
        ownerKey = key
        self.label = label
        return true
    }

    /// Words on their way to a draft. A live take goes at the end of the field. A take transcribed again
    /// (`recovered`) puts the words the draft misses back at their place (DictationMerge, issue #18).
    struct Arrival: Equatable {
        var text: String
        var take: UUID?
        var recovered: DictationRecording?
    }

    /// Takes whose words wait in `pending`, or sit in a draft or in a message on its way: their audio stays
    /// until the message is sent or the draft thrown away (DictationDraftTakes, issue #18).
    var inFlightTakes: Set<UUID> { DictationDraftTakes.shared.ids.union(pending.values.joined().compactMap(\.take)) }

    func deliver(_ text: String) {
        guard let key = ownerKey else {
            // No draft owns the take (#19 G3): never drop the words. They go to the clipboard, and the take
            // stays in Saved dictations with its text (its audio is kept by the journal).
            UIPasteboard.general.string = text
            MSDictationLive.shared.refreshSaved()
            return
        }
        pending[key, default: []].append(Arrival(text: text, take: endedTake()))
        // "Make issues" gets the same words with [mm:ss] markers; the draft never shows them (#19).
        MSDictationLive.shared.offerIssues(marked: MobileDictation.shared.session.lastMarkedText ?? text, key: key, label: label)
        live[key] = nil
        revision += 1
    }

    /// The take that just ended gave these words to a draft: whole, or with stretches still to transcribe.
    private func endedTake() -> UUID? {
        guard let id = MobileDictation.shared.session.recordingId, let r = DictationDraftTakes.shared.journal.recording(id),
              r.state == .transcribed || r.lastError == "partial" else { return nil }
        return id
    }

    /// The field of `key` was emptied (the message went to the outbox, or the user cleared it): the audio
    /// of the takes it held can go.
    func fieldCleared(_ key: String) { DictationDraftTakes.shared.confirm(key) }

    /// Texte d'une dictée récupérée (journal audio) : va au brouillon d'origine, pas au brouillon courant.
    func deliver(_ take: DictationRecording, to key: String) {
        pending[key, default: []].append(Arrival(text: take.text ?? "", take: take.id, recovered: take))
        revision += 1
    }

    func setLive(_ text: String) {
        guard let key = ownerKey else { return }
        live[key] = text.isEmpty ? nil : text
        revision += 1
    }

    /// `text` with the words that waited for the draft `key`, nil when none did.
    func take(_ key: String, into text: String) -> String? {
        guard let arrivals = pending.removeValue(forKey: key) else { return nil }
        var out = text
        for a in arrivals {
            if let r = a.recovered { out = DictationMerge.insert(r, into: out) }
            else { out += (out.isEmpty || out.hasSuffix(" ") ? "" : " ") + a.text }
            if let id = a.take { DictationDraftTakes.shared.hold(id, in: key) }
        }
        return out
    }

    /// Dictée activée dans Settings > Voice et reconnaissance Speech disponible.
    static var isAvailable: Bool {
        let key = "fondation.mobile.dictation"
        let enabled = UserDefaults.standard.object(forKey: key) == nil ? true : UserDefaults.standard.bool(forKey: key)
        return enabled && MobileDictation.speechAvailable
    }
}

/// Ajoute le texte dicté au brouillon visible. Pendant l'écoute,
/// le texte partiel s'affiche dans le champ après le texte déjà tapé, puis le texte final le remplace.
struct MSGlobalVoiceOwner: ViewModifier {
    let key: String
    @Binding var text: String
    @State private var voice = MSGlobalVoice.shared
    /// Texte du champ sans le partiel (nil hors dictée).
    @State private var base: String?

    func body(content: Content) -> some View {
        content
            .onAppear { apply() }
            .onDisappear { if let base { text = base; self.base = nil } }
            .onChange(of: voice.revision) { _, _ in apply() }
            .onChange(of: voice.pending[key]) { _, v in if v != nil { apply() } }
            .onChange(of: text) { old, new in
                if !old.isEmpty, new.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { voice.fieldCleared(key) }
            }
    }

    private func apply() {
        if let base { text = base }
        if let filled = voice.take(key, into: text) { text = filled }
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
            Image(systemName: "gearshape").glyphFont(17).foregroundStyle(MStyle.muted)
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
