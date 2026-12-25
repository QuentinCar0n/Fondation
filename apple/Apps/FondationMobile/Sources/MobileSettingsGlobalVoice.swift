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
    /// The take was stopped while its engine got ready: its recording row goes at once.
    private(set) var stopAsked = false
    /// Field of the take in progress, in the draft `ownerKey` (MobileDictationField). It starts with the take, and goes
    /// into `pending` with its final words.
    @ObservationIgnored private var field: MobileDictationField?
    /// The composers that hold each draft, its kept text back in their field. The words of a take enter the last one
    /// only, and not while another screen covers it (#18).
    @ObservationIgnored private var composers: [String: [Composer]] = [:] { didSet { follow() } }
    /// The drafts whose composer the person sees: what it says of its dictation is not said elsewhere on the screen.
    private(set) var onScreen: Set<String> = []
    private struct Composer { let id: UUID; var covered = false; let empty: @MainActor () -> Void }

    /// Démarre (ou arrête) la dictée pour le brouillon `key`.
    func toggle(key: String, label: String) {
        let d = MobileDictation.shared
        if d.recording || d.session.phase == .preparing { stop(); return }
        guard claim(key, label: label, phase: d.session.phase) else { return }
        d.start(onText: { [weak self] text in self?.deliver(text) }, onPartial: { [weak self] in self?.setLive($0) })
    }

    /// Ends the take, also while its engine gets ready: what the microphone caught becomes text.
    func stop() {
        let d = MobileDictation.shared
        stopAsked = d.session.phase == .preparing
        d.stop()
    }

    /// The next take writes to `key`. Refused while a take gets ready or becomes text: its words belong to the
    /// draft that started it (#19).
    func claim(_ key: String, label: String, phase: DictationSession.Phase) -> Bool {
        guard phase == .idle else { return false }
        ownerKey = key
        self.label = label
        field = MobileDictationField()
        stopAsked = false
        return true
    }

    /// Words on their way to a draft. A live take goes at the end of the field. A take transcribed again
    /// (`recovered`) puts the words the draft misses back at their place (DictationMerge, issue #18).
    struct Arrival: Equatable {
        var text: String
        var take: UUID?
        var recovered: DictationRecording?
        /// Where the final words go: the place of the live ones.
        var field: MobileDictationField?

        func added(to draft: String) -> String {
            if let recovered { return DictationMerge.insert(recovered, into: draft) }
            var place = field ?? MobileDictationField()
            return place.write(text, over: draft)
        }
    }

    func deliver(_ text: String) {
        guard let key = ownerKey else {
            // No draft owns the take (#19 G3): never drop the words. They go to the clipboard, and the take
            // stays in Saved dictations with its text (its audio is kept by the journal).
            UIPasteboard.general.string = text
            MSDictationLive.shared.refreshSaved()
            return
        }
        pending[key, default: []].append(Arrival(text: text, take: endedTake(), field: field))
        field = nil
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

    /// `text` with the words that waited for the draft `key`, nil when none did. `editing`: the field holds a queued
    /// message, not the draft. Words recovered for the draft wait until it is back.
    func take(_ key: String, into text: String, editing: Bool = false) -> String? {
        let all = pending[key] ?? [], later = editing ? all.filter { $0.recovered != nil } : []
        guard later.count < all.count else { return nil }
        pending[key] = later.isEmpty ? nil : later
        var out = text
        for a in all where !editing || a.recovered == nil {
            // A new take writes there now: its own words stay the last ones.
            if key == ownerKey, let changed = field?.change(out, { a.added(to: $0) }) { out = changed } else { out = a.added(to: out) }
            if let id = a.take { DictationDraftTakes.shared.hold(id, in: key) }
        }
        return out
    }

    // MARK: The composer that shows a draft (#18)

    private func follow() {
        let now = Set(composers.filter { $0.value.last?.covered == false }.keys)
        if now != onScreen { onScreen = now }
    }

    /// The composer shows the draft `key` again, its kept words are in `text`. Answers them with the words that waited.
    /// `empty` empties this composer when the message of the draft leaves without it (`empty(_:)`).
    func show(_ key: String, in composer: UUID, _ text: String, kept: String? = nil, empty: @escaping @MainActor () -> Void) -> String {
        // One rebuilt in place shows before the old one goes: the words of the take leave that one.
        if let last = composers[key]?.last, last.id != composer { letGo(key) }
        composers[key, default: []].removeAll { $0.id == composer || $0.covered }
        composers[key, default: []].append(Composer(id: composer, empty: empty))
        return fill(key, text, by: composer, kept: kept) ?? text
    }

    func shows(_ key: String, _ composer: UUID) -> Bool {
        guard let last = composers[key]?.last else { return false }
        return last.id == composer && !last.covered
    }

    /// A composer has the draft, on screen or under another one.
    func isHeld(_ key: String) -> Bool { composers[key]?.isEmpty == false }

    /// `text` with the words that wait for the draft, live or final. nil: another composer gets them, or none yet.
    /// `kept`: where the text of the field is kept when it is not the draft, a queued message being edited.
    func fill(_ key: String, _ text: String, by composer: UUID, kept: String? = nil) -> String? {
        guard shows(key, composer) else { return nil }
        var out = text
        if key == ownerKey, field != nil || live[key] != nil {
            var place = field ?? MobileDictationField()
            out = place.write(live[key] ?? "", over: text)
            field = place
        }
        guard let filled = take(key, into: out, editing: kept != nil) else { return out }
        // Final words are kept from this moment, not at the next update: the screen can change in between.
        if let mine = typed(filled, in: key, by: composer) { MobileKeptDraft.save(kept ?? key, text: mine) }
        return filled
    }

    /// What the draft keeps of `text`: never the live words. Their audio is in the journal, and they are written once,
    /// at the end of the take. nil: this text is not the one of the draft, nothing is kept.
    func typed(_ text: String, in key: String, by composer: UUID) -> String? {
        guard let holders = composers[key], holders.contains(where: { $0.id == composer }) else { return nil }
        let writes = key == ownerKey && field != nil
        guard writes || pending[key] != nil else { return text }
        guard holders.last?.id == composer else { return nil }
        if writes { return field?.typed(text) }
        guard let i = waitingField(key), var place = pending[key]?[i].field else { return text }
        return place.typed(text)
    }

    /// Another screen covers the composer, or it goes away: `text` without the words of the take, which wait again.
    /// nil: it did not get them.
    func leave(_ key: String, _ text: String, by composer: UUID, covered: Bool = false) -> String? {
        guard let at = composers[key]?.firstIndex(where: { $0.id == composer }) else { return nil }
        let last = at + 1 == composers[key]?.count
        if covered { composers[key]?[at].covered = true } else { composers[key]?.remove(at: at) }
        guard last else { return nil }
        if key == ownerKey, let left = field?.leave(text) { return left }
        guard let i = waitingField(key), let left = pending[key]?[i].field?.leave(text) else { return text }
        return left
    }

    /// The words of the take are in no field any more: they are all written again in the next one.
    func letGo(_ key: String) {
        if key == ownerKey { field?.leave() }
        if let i = waitingField(key) { pending[key]?[i].field?.leave() }
    }

    /// The take that is over and whose final words take the place of the live ones at the next update.
    private func waitingField(_ key: String) -> Int? { pending[key]?.lastIndex { $0.field != nil } }

    /// The message of the draft left without its composer (MobileSendAfterDictation): one that shows it is emptied.
    func empty(_ key: String) { composers[key]?.last?.empty() }

    /// The draft goes to another key, with the take that writes to it (MobileVoiceKey.moveDraft).
    func move(from key: String, to other: String) {
        guard key != other else { return }
        if ownerKey == key {
            ownerKey = other
            // After a kill, its words are found again for the project picked too.
            if field != nil, let id = MobileDictation.shared.session.recordingId { DictationDraftTakes.shared.journal.update(id) { $0.originKey = other } }
        }
        if let words = live.removeValue(forKey: key) { live[other] = words }
        if let waiting = pending.removeValue(forKey: key) { pending[other, default: []] += waiting }
    }

    /// Dictée activée dans Settings > Voice et reconnaissance Speech disponible.
    static var isAvailable: Bool {
        let key = "fondation.mobile.dictation"
        let enabled = UserDefaults.standard.object(forKey: key) == nil ? true : UserDefaults.standard.bool(forKey: key)
        return enabled && MobileDictation.speechAvailable
    }
}

/// Ajoute le texte dicté au brouillon visible. Pendant l'écoute, le texte partiel s'affiche dans le champ, puis le
/// texte final le remplace ; ce que la personne tape ou corrige reste (MobileDictationField, #18).
struct MSGlobalVoiceOwner: ViewModifier {
    let key: String
    let composer: UUID
    /// The field holds this queued message, not the draft of `key`.
    let editing: String?
    @Binding var text: String
    @State private var voice = MSGlobalVoice.shared

    func body(content: Content) -> some View {
        content
            .onChange(of: voice.revision) { _, _ in fill() }
            .onChange(of: voice.pending[key]) { _, v in if v != nil { fill() } }
            .onChange(of: editing) { _, now in if now == nil { fill() } }
            .onChange(of: text) { old, new in
                guard editing == nil, voice.shows(key, composer) else { return } // live words that leave the field clear nothing
                if !old.isEmpty, new.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { voice.fieldCleared(key) }
            }
    }

    /// The same text is not written again: the cursor stays where the person types.
    private func fill() {
        if let filled = voice.fill(key, text, by: composer, kept: editing), filled != text { text = filled }
    }
}

/// When a composer takes its draft back, and when it lets it go (#18). One modifier: the chain of MobileShell is long
/// enough for the type checker.
struct MSGlobalVoiceScreen: ViewModifier {
    let key: String
    let covered: Bool
    let focused: Bool
    let claim: @MainActor () -> Void
    /// `covered`: under another screen, else gone.
    let leave: @MainActor (_ covered: Bool) -> Void
    /// The person writes here.
    let focus: @MainActor () -> Void
    let move: @MainActor (_ old: String, _ key: String) -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: covered) { _, now in if now { leave(true) } else { claim() } }
            .onChange(of: key) { old, new in move(old, new) }
            .onChange(of: focused) { _, on in if on { focus() } }
            .onDisappear { leave(false) }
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
