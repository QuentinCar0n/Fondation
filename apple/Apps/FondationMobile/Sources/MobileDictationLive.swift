import ActivityKit
import AudioToolbox
import FondationKit
import FondationWidgetCore
import SwiftUI
import UIKit

// Dictée sur l'iPhone, partie « rien ne se perd » :
// 1. MSDictationLive : Live Activity et Dynamic Island (point rouge, durée, niveau, Stop / Pause, puis
//    « Transcribing… n segments »), alerte immédiate (haptique + Live Activity) quand le micro ne capte
//    rien, pause visible (appel, Siri) avec reprise.
// 2. Dictées enregistrées : l'audio de chaque prise est dans le journal (FondationSpeech/DictationJournal).
//    Au lancement et au retour du Mac, les dictées sans texte confirmé apparaissent avec « Transcribe » ou
//    « Retry » ; le texte va au brouillon d'origine. L'audio n'est supprimé qu'après le texte, ou à la demande.
// L'app garde le micro en arrière-plan (UIBackgroundModes audio, InfoExtra.plist).

@MainActor
@Observable
final class MSDictationLive {
    static let shared = MSDictationLive()

    /// Dictées enregistrées sans texte confirmé (hors prise en cours).
    private(set) var saved: [DictationRecording] = []
    /// Dictées en cours de transcription (id).
    private(set) var transcribing: Set<UUID> = []
    private(set) var lastMessage: String?

    @ObservationIgnored private var activity: Activity<FondationDictationAttributes>?
    @ObservationIgnored private var lastState: FondationDictationAttributes.ContentState?
    @ObservationIgnored private var lastPush = Date.distantPast
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var lastWarning: String?
    @ObservationIgnored private var wasConnected = false
    @ObservationIgnored private var lastPhase: DictationSession.Phase = .idle
    @ObservationIgnored private weak var store: FondationStoreViewModel?
    /// Keeps the process running after Stop until the text is final, and while saved takes are transcribed (#19).
    @ObservationIgnored private let finishHold = MSBackgroundHold("dictation-finish")
    @ObservationIgnored private let recoveryHold = MSBackgroundHold("dictation-recovery")

    let journal = DictationDraftTakes.shared.journal

    /// Branche les boutons de la Live Activity et le suivi de la dictée. Appelé une fois au lancement.
    func start(_ store: FondationStoreViewModel) {
        self.store = store
        MSDictationLaunch.install() // normally done by the app delegate already
        // A draft that did not survive the last run no longer holds its takes: they come back as saved.
        DictationDraftTakes.shared.reconcile { key in
            key.hasPrefix("message:") ? MessageOutbox.shared.messages.contains { DictationDraftTakes.message($0.runId ?? $0.id) == key }
                : !key.hasPrefix("draft:") ? ComposerDraftStore.shared.hasDraft(key)
                : MobilePendingTasks.shared.draftText(projectId: MobileVoiceKey.projectId(ofDraft: key)) != nil
        }
        finishHold.onExpire = { [weak self] in self?.lastMessage = "Saved, transcribes when you open Fondation" }
        refreshSaved()
        recoverOnLaunch()
        loop?.cancel()
        loop = Task { [weak self] in
            while !Task.isCancelled {
                self?.tick()
                try? await Task.sleep(for: .milliseconds(400))
            }
        }
    }

    /// "Make issues" for the last take of a thread (#19): its text with `[mm:ss]` markers.
    struct IssuesOffer: Equatable { let threadId: String; let label: String; let marked: String }
    private(set) var issuesOffer: IssuesOffer?

    /// Juste avant une prise : la Live Activity précédente (« Transcribed ») laisse la place.
    func willStart() { lastWarning = nil; issuesOffer = nil }

    /// A take ended in a thread's draft: offer to turn it into issues. A new-chat draft has no thread yet.
    func offerIssues(marked: String, key: String, label: String?) {
        guard !key.hasPrefix("draft:"), !marked.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        issuesOffer = IssuesOffer(threadId: key, label: label ?? "this chat", marked: marked)
    }

    /// Sends the take, with its markers, to the current thread as a normal message. The agent shows issue
    /// drafts first (owner decision); the draft text itself is left as it is.
    func makeIssues() {
        guard let o = issuesOffer, let store else { return }
        issuesOffer = nil
        let thread = ((store.shell?.activeThreads ?? []) + store.settledThreads).first { $0.id == o.threadId }
        MobileThreadOutbox.shared.enqueue(threadId: o.threadId, text: DictationTimestamps.makeIssuesPrompt(o.marked),
                                          provider: thread?.providerInstanceId, model: nil, runtimeMode: "auto")
        lastMessage = store.isConnected ? "Sent to \(o.label): issue drafts come first" : "Will send to \(o.label) when connected"
        Task { await MobileThreadOutbox.shared.flush(host: store) }
    }

    func dismissIssues() { issuesOffer = nil }

    /// Stop was asked (button, Live Activity, auto end): the process stays alive until the text is final.
    func holdWhileFinishing() { finishHold.begin() }

    private func tick() {
        let s = MobileDictation.shared.session
        if s.phase == .finishing { finishHold.begin() } else if s.phase == .idle, finishHold.isHeld, activity == nil { finishHold.end() }
        syncActivity(s)
        // Fin d'une prise : la dictée gardée sans texte rejoint la liste « Transcribe / Retry ».
        if s.phase == .idle && lastPhase != .idle { refreshSaved() }
        lastPhase = s.phase
        // Alerte micro : tout de suite, avec un retour haptique (aussi en arrière-plan : vibration).
        if let w = s.micWarning, w != lastWarning {
            Haptics.error()
            AudioServicesPlayAlertSound(SystemSoundID(kSystemSoundID_Vibrate))
        }
        lastWarning = s.micWarning
        // Retour du Mac : nouvel essai des dictées dont la transcription a échoué. The take in progress is
        // told too: it says so in one calm line, and sends its missed segments again on the return (#18).
        let connected = store?.isConnected ?? false
        if connected != wasConnected { s.connectionChanged(connected) }
        if connected && !wasConnected { retryFailed() }
        wasConnected = connected
    }

    // MARK: Live Activity

    private func status(_ s: DictationSession) -> String? {
        switch s.phase {
        // Le point rouge n'apparaît qu'une fois le micro confirmé (premier tampon non nul), sinon alerte.
        case .recording: s.isPaused ? "paused" : s.micWarning != nil ? "warning" : s.micConfirmed ? "recording" : nil
        case .finishing: "transcribing"
        case .preparing, .idle: nil
        }
    }

    private func syncActivity(_ s: DictationSession) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        guard let status = status(s) else {
            if s.phase == .idle, activity != nil { endActivity(s) }
            return
        }
        let level = Double(s.levels.suffix(4).max() ?? 0)
        // The clock shows recorded time: paused time is skipped, and the clock stops during a pause.
        let started = s.recordingStartedAt.map { $0.addingTimeInterval(s.pausedTotal) } ?? lastState?.startedAt ?? .now
        var state = FondationDictationAttributes.ContentState(
            status: status, startedAt: started,
            level: (level * 10).rounded() / 10, segments: s.pendingSegments,
            message: status == "paused" || status == "warning" ? (s.micWarning ?? s.notice) : nil)
        state.pausedAt = status == "paused" ? s.pausedSince : nil
        state.takeId = s.recordingId?.uuidString
        if activity == nil {
            let attrs = FondationDictationAttributes(label: MSGlobalVoice.shared.label ?? "Dictation")
            activity = try? Activity.request(attributes: attrs, content: ActivityContent(state: state, staleDate: nil))
            lastState = state
            lastPush = .now
            return
        }
        // Changement d'état : tout de suite. Niveau seul : au plus une mise à jour par seconde.
        let changed = state.status != lastState?.status || state.segments != lastState?.segments || state.message != lastState?.message
            || state.startedAt != lastState?.startedAt
        guard changed || (state.level != lastState?.level && Date().timeIntervalSince(lastPush) >= 1) else { return }
        lastState = state
        lastPush = .now
        let id = activity?.id
        Task.detached { await Self.find(id)?.update(ActivityContent(state: state, staleDate: nil)) }
    }

    private func endActivity(_ s: DictationSession) {
        // A take whose text is ready (`transcribed`) is done: its audio only waits for the draft to take it.
        let kept = s.recordingId.map { id in journal.pending().contains { $0.id == id && $0.state != .transcribed } } ?? false
        let final = FondationDictationAttributes.ContentState(status: kept ? "saved" : "done", startedAt: lastState?.startedAt ?? .now)
        let id = activity?.id
        activity = nil
        lastState = nil
        let hold = finishHold
        Task {
            await Self.find(id)?.end(ActivityContent(state: final, staleDate: nil), dismissalPolicy: .after(.now.addingTimeInterval(4)))
            hold.end() // the text is final and the Live Activity says so: iOS may suspend the app now
        }
        refreshSaved()
    }

    nonisolated private static func find(_ id: String?) -> Activity<FondationDictationAttributes>? {
        Activity<FondationDictationAttributes>.activities.first { $0.id == id }
    }

    // MARK: Dictées enregistrées

    func refreshSaved() {
        let current = MobileDictation.shared.session.phase == .idle ? nil : MobileDictation.shared.session.recordingId
        // A transcribed take on its way to the field is not "saved" (no banner flash); after a kill it is.
        let inFlight = MSGlobalVoice.shared.inFlightTakes
        saved = journal.pending().filter { $0.id != current && $0.seconds > 0.3 && !inFlight.contains($0.id) }
    }

    /// Transcrit une dictée enregistrée et insère le texte dans son brouillon d'origine.
    func transcribe(_ id: UUID) {
        guard !transcribing.contains(id) else { return }
        transcribing.insert(id)
        let journal = journal
        let backends = MobileDictation.shared.backends
        Task {
            defer { transcribing.remove(id); refreshSaved() }
            let rec = journal.recording(id)
            do {
                // Text already written (app killed before the draft took it): no second transcription.
                let text: String
                if rec?.state == .transcribed, let ready = rec?.text, !ready.isEmpty { text = ready }
                else { text = try await DictationRecovery.transcribe(id, journal: journal, settings: DictationSettings.load(), backends: backends) }
                if let key = rec?.originKey, let done = journal.recording(id) {
                    // The audio stays until the text leaves the draft (sent or cleared), as for a live take (#18).
                    MSGlobalVoice.shared.deliver(done, to: key)
                    lastMessage = "Added to \(rec?.originLabel ?? "the draft")"
                } else {
                    // No draft to receive it: the text stays in Saved dictations, and is on the clipboard.
                    UIPasteboard.general.string = text
                    lastMessage = "Copied to the clipboard"
                }
            } catch {
                lastMessage = "Couldn\u{2019}t transcribe yet, the audio is kept"
            }
        }
    }

    /// "Retry" on the error pill. A failed transcription has its audio: that audio is transcribed again,
    /// never a new recording in its place (#18). Any other error starts a new take.
    func retryAfterError() {
        let d = MobileDictation.shared
        guard d.error == .transcriptionFailed, let id = d.session.recordingId, journal.recording(id) != nil else { d.retry(); return }
        d.dismissError()
        transcribe(id)
    }

    /// Suppression demandée par l'utilisateur.
    func delete(_ id: UUID) {
        journal.remove(id)
        refreshSaved()
    }

    private func retryFailed() { recoverAll() }

    /// At launch: wait a little for the Mac (better engines), then transcribe what a kill or a failure left.
    private func recoverOnLaunch() {
        Task { [weak self] in
            for _ in 0..<16 where !(self?.store?.isConnected ?? true) { try? await Task.sleep(for: .milliseconds(500)) }
            self?.recoverAll()
        }
    }

    /// Transcribes every saved take that needs it, with no tap (#19 G9). A take whose text is ready is
    /// never put in a draft on its own (the draft may already hold it): it waits in Saved dictations.
    private func recoverAll() {
        refreshSaved()
        let current = MobileDictation.shared.session.phase == .idle ? nil : MobileDictation.shared.session.recordingId
        let busy = transcribing.union(MSGlobalVoice.shared.inFlightTakes).union(current.map { [$0] } ?? [])
        let plan = journal.recoveryPlan(excluding: busy)
        guard !plan.transcribe.isEmpty else { return }
        recoveryHold.begin()
        lastMessage = plan.transcribe.count == 1 ? "Transcribing a recovered dictation" : "Transcribing \(plan.transcribe.count) recovered dictations"
        for id in plan.transcribe { transcribe(id) }
        Task { [weak self] in
            while !(self?.transcribing.isEmpty ?? true) { try? await Task.sleep(for: .milliseconds(300)) }
            self?.recoveryHold.end()
        }
    }

    func dismissMessage() { lastMessage = nil }
}

/// Bannières de dictée au-dessus de l'app : micro qui ne capte rien, pause, dictées enregistrées.
struct MSDictationLiveBanners: ViewModifier {
    let store: FondationStoreViewModel
    @State private var live = MSDictationLive.shared
    @State private var dictation = MobileDictation.shared
    @State private var showSaved = false

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                VStack(spacing: 6) {
                    if dictation.session.phase == .recording, let w = dictation.session.micWarning {
                        banner(icon: "mic.slash.fill", text: w, tint: .orange) { EmptyView() }
                            .accessibilityAddTraits(.isStaticText)
                    } else if dictation.session.isPaused {
                        banner(icon: "pause.circle.fill", text: dictation.session.notice ?? "Recording paused", tint: .orange) {
                            Button("Resume") { dictation.resume() }.textFont(13, weight: .semibold)
                        }
                    }
                    if !live.saved.isEmpty && dictation.session.phase == .idle {
                        banner(icon: "waveform.badge.exclamationmark", text: savedTitle, tint: FStyle.accentAuto) {
                            Button("Review") { showSaved = true }.textFont(13, weight: .semibold)
                        }
                    }
                    if dictation.session.phase == .idle, let offer = live.issuesOffer {
                        banner(icon: "ladybug", text: "Turn this dictation into issues for \(offer.label)", tint: FStyle.accentAuto) {
                            HStack(spacing: 10) {
                                Button("Make issues") { live.makeIssues() }.textFont(13, weight: .semibold)
                                Button { live.dismissIssues() } label: { Image(systemName: "xmark") }
                                    .accessibilityLabel("Dismiss")
                            }
                        }
                    }
                    if let m = live.lastMessage {
                        banner(icon: "text.bubble", text: m, tint: .secondary) {
                            Button { live.dismissMessage() } label: { Image(systemName: "xmark") }
                                .accessibilityLabel("Dismiss")
                        }
                        .task { try? await Task.sleep(for: .seconds(4)); live.dismissMessage() }
                    }
                }
                .padding(.horizontal, 12)
                .animation(MobileMotion.snappy, value: dictation.session.micWarning)
                .animation(MobileMotion.snappy, value: live.saved.count)
            }
            .sheet(isPresented: $showSaved) { MSSavedDictationsSheet() }
            .onReceive(NotificationCenter.default.publisher(for: MSDictationLaunch.openReview)) { _ in showSaved = true }
            .task { live.start(store) }
    }

    private var savedTitle: String {
        let ready = live.saved.filter { $0.state == .transcribed }.count
        let n = live.saved.count
        if ready == n { return n == 1 ? "1 dictation ready to add" : "\(n) dictations ready to add" }
        return n == 1 ? "1 dictation not transcribed" : "\(n) dictations not transcribed"
    }

    private func banner<A: View>(icon: String, text: String, tint: Color, @ViewBuilder action: () -> A) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).foregroundStyle(tint)
            Text(text).textFont(13, weight: .medium).lineLimit(2)
            Spacer(minLength: 4)
            action()
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .transition(.move(edge: .top).combined(with: .opacity))
    }
}

/// Dictées enregistrées sans texte : Transcribe (jamais essayée, ou app tuée), Retry (échec), suppression.
struct MSSavedDictationsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var live = MSDictationLive.shared
    @State private var confirmDelete: UUID?

    var body: some View {
        NavigationStack {
            FGroupedList {
                ForEach(live.saved) { r in
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(r.originLabel ?? "Dictation").textFont(15, weight: .medium).lineLimit(1)
                            Text(detail(r)).textFont(12).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if live.transcribing.contains(r.id) {
                            ProgressView()
                        } else {
                            Button(r.state == .transcribed ? "Add to draft" : r.state == .failed ? "Retry" : "Transcribe") { live.transcribe(r.id) }
                                .buttonStyle(.bordered)
                        }
                    }
                    .swipeActions {
                        Button("Delete", role: .destructive) { confirmDelete = r.id }
                    }
                }
            }
            .overlay { if live.saved.isEmpty { ContentUnavailableView("No saved dictations", systemImage: "waveform") } }
            .navigationTitle("Saved dictations")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .confirmationDialog("Delete this recording?", isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } }),
                                titleVisibility: .visible) {
                Button("Delete recording", role: .destructive) { if let id = confirmDelete { live.delete(id) } }
            } message: {
                Text("The audio has no transcript yet. It can't be recovered after deletion.")
            }
            .onAppear { live.refreshSaved() }
        }
    }

    private func detail(_ r: DictationRecording) -> String {
        let secs = Int(r.seconds.rounded())
        let len = "\(secs / 60):\(String(format: "%02d", secs % 60))"
        let when = r.createdAt.formatted(date: .abbreviated, time: .shortened)
        switch r.state {
        case .recording: return "\(len) · \(when) · interrupted"
        case .failed where r.lastError == "partial": return "\(len) · \(when) · partly transcribed, text in the draft"
        case .failed: return "\(len) · \(when) · failed\(r.attempts > 1 ? " \(r.attempts)×" : "")"
        case .transcribed: return "\(len) · \(when) · text ready"
        case .stopped: return "\(len) · \(when)"
        }
    }
}

extension View {
    /// Live Activity de dictée, alertes micro et dictées enregistrées (MSDictationLive).
    func msDictationLive(store: FondationStoreViewModel) -> some View { modifier(MSDictationLiveBanners(store: store)) }
}
