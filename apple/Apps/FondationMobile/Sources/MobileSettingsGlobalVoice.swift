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
    var pending: [String: String] = [:]
    /// Texte partiel de la dictée en cours, par brouillon (affiché dans le champ, remplacé par le final).
    var live: [String: String] = [:]
    /// Change à chaque texte partiel ou final : un seul `onChange` dans le brouillon applique les deux dans l'ordre.
    var revision = 0

    /// Démarre (ou arrête) la dictée pour le brouillon `key`.
    func toggle(key: String, label: String) {
        let d = MobileDictation.shared
        if d.recording { d.stop(); return }
        ownerKey = key
        self.label = label
        d.start(onText: { [weak self] text in self?.deliver(text) }, onPartial: { [weak self] in self?.setLive($0) })
    }

    /// Journal takes whose text waits in `pending`, then sits in the field, by draft. A field lives in
    /// memory only, so the audio goes once its text leaves the field (sent, or cleared by the user);
    /// after a kill the take comes back as "text ready" in Saved dictations (issue #18).
    var pendingTakes: [String: [UUID]] = [:]
    var fieldTakes: [String: [UUID]] = [:]
    var inFlightTakes: Set<UUID> { Set(pendingTakes.values.joined()).union(fieldTakes.values.joined()) }

    func deliver(_ text: String) {
        guard let key = ownerKey else {
            // No draft owns the take (#19 G3): never drop the words. They go to the clipboard, and the take
            // stays in Saved dictations with its text (its audio is kept by the journal).
            UIPasteboard.general.string = text
            MSDictationLive.shared.refreshSaved()
            return
        }
        let prior = pending[key] ?? ""
        pending[key] = prior.isEmpty ? text : prior + " " + text
        if let id = MobileDictation.shared.deliveredTakeId { pendingTakes[key, default: []].append(id) }
        // "Make issues" gets the same words with [mm:ss] markers; the draft never shows them (#19).
        MSDictationLive.shared.offerIssues(marked: MobileDictation.shared.session.lastMarkedText ?? text, key: key, label: label)
        live[key] = nil
        revision += 1
    }

    /// The field of `key` now holds the dictated text.
    func confirmTaken(_ key: String) {
        guard let ids = pendingTakes.removeValue(forKey: key), !ids.isEmpty else { return }
        fieldTakes[key, default: []] += ids
        let journal = DictationJournal(root: DictationJournal.defaultRoot())
        for id in ids { journal.update(id) { $0.deliveredAt = .now } }
    }

    /// The field of `key` was emptied (the message went to the outbox, or the user cleared it): the audio
    /// of the takes it held can go.
    func fieldCleared(_ key: String) {
        guard let ids = fieldTakes.removeValue(forKey: key), !ids.isEmpty else { return }
        let journal = DictationJournal(root: DictationJournal.defaultRoot())
        for id in ids { journal.remove(id) }
    }

    /// Texte d'une dictée récupérée (journal audio) : va au brouillon d'origine, pas au brouillon courant.
    /// `take`: its audio stays until the text leaves the field, as for a live take (#18).
    func deliver(_ text: String, to key: String, take: UUID? = nil) {
        let prior = pending[key] ?? ""
        pending[key] = prior.isEmpty ? text : prior + " " + text
        if let take { pendingTakes[key, default: []].append(take) }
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
        if let t = voice.take(key) {
            text += (text.isEmpty || text.hasSuffix(" ") ? "" : " ") + t
            voice.confirmTaken(key)
        }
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
