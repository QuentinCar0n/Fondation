import ActivityKit
import AudioToolbox
import FondationKit
import FondationWidgetCore
import SwiftUI
import UIKit

// Dictée sur l'iPhone, partie « rien ne se perd » :
// 1. MSDictationLive : Live Activity et Dynamic Island (point rouge, durée, niveau, Stop / Pause, puis
//    « Transcribing… n segments »), alerte immédiate (haptique + Live Activity) quand le micro ne capte
//    rien. Une pause se voit dans le compositeur et la Live Activity, jamais au-dessus de l'app (#10).
// 2. Dictées enregistrées : l'audio de chaque prise est dans le journal (FondationSpeech/DictationJournal).
//    Au lancement, au retour du Mac ou du réseau, les dictées à qui il manque du texte sont transcrites sans
//    geste (règles : MobileDictationRetries.swift) et restent dans la liste avec « Transcribe » ou « Retry » ;
//    le texte va au brouillon qui tient la prise. L'audio n'est supprimé qu'après le texte, ou à la demande.
// L'app garde le micro en arrière-plan (UIBackgroundModes audio, InfoExtra.plist).

@MainActor
@Observable
final class MSDictationLive {
    static let shared = MSDictationLive()

    /// Dictées enregistrées sans texte confirmé (hors prise en cours).
    private(set) var saved: [DictationRecording] = []
    /// Dictées en cours de transcription (id).
    private(set) var transcribing: Set<UUID> = []
    /// The last take whose end `saved` knows of.
    private(set) var readTake: UUID?
    /// Failed takes whose line in the composer was closed: the banner and the list still offer them.
    private(set) var hidden: Set<UUID> = []
    private(set) var lastMessage: String?
    /// Why the last take ended when nobody stopped it: said by the Live Activity, and by the app until the banner is
    /// closed or a new take starts (#19). On disk, because iOS may evict the app before the person is back.
    private(set) var endReason: String? = UserDefaults.standard.string(forKey: MSDictationLive.endReasonKey)
    static let endReasonKey = "fondation.dictation.endReason"

    @ObservationIgnored private var activity: Activity<FondationDictationAttributes>?
    @ObservationIgnored private var lastState: FondationDictationAttributes.ContentState?
    @ObservationIgnored private var lastPush = Date.distantPast
    @ObservationIgnored private var lastStale: Date?
    /// Last time the activity lit up to say why a take ended.
    @ObservationIgnored private var alertedAt = Date.distantPast
    /// The person stopped the take in progress: its end needs no reason.
    @ObservationIgnored private var stopAsked = false
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var lastWarning: String?
    @ObservationIgnored private var wasConnected = false
    @ObservationIgnored private var lastPhase: DictationSession.Phase = .idle
    @ObservationIgnored private var lastOnScreen: Set<String> = []
    @ObservationIgnored private var front: NSObjectProtocol?
    @ObservationIgnored private weak var store: FondationStoreViewModel?
    /// Keeps the process running after Stop until the text is final, and while saved takes are transcribed (#19).
    @ObservationIgnored private let finishHold = MSBackgroundHold("dictation-finish")
    @ObservationIgnored private let recoveryHold = MSBackgroundHold("dictation-recovery")
    /// Saved takes (#18): when they are tried again, whether one is at work, the ones the person asked for, and those
    /// whose new words are on their way to a draft.
    @ObservationIgnored private var clock: MSDictationRetryClock
    @ObservationIgnored private var working = false
    @ObservationIgnored private var asked: Set<UUID> = []
    @ObservationIgnored private var handing: Set<UUID> = []
    /// Stand-ins of the engines, of the host and of the clipboard (tests).
    @ObservationIgnored var engines: (@MainActor (UUID) async throws -> String)?
    @ObservationIgnored var askIfGone: (@MainActor (String) async -> Bool)?
    @ObservationIgnored var copy: @MainActor (String) -> Void = { UIPasteboard.general.string = $0 }

    let journal: DictationJournal
    /// The session of the app and what holds the words of its takes, other ones in tests.
    private let session: DictationSession
    private let takes: DictationDraftTakes
    private let voice: MSGlobalVoice
    private let outbox: MessageOutbox
    private let networkReturns: @MainActor () -> Int

    init(session: DictationSession = MobileDictation.shared.session, takes: DictationDraftTakes = .shared,
         voice: MSGlobalVoice = .shared, outbox: MessageOutbox = .shared,
         networkReturns: @escaping @MainActor () -> Int = { NetworkReturn.shared.count }) {
        self.session = session
        self.takes = takes
        self.voice = voice
        self.outbox = outbox
        self.networkReturns = networkReturns
        journal = takes.journal
        clock = MSDictationRetryClock(returns: networkReturns())
        watchPhase()
        watchTakes()
    }

    /// Branche les boutons de la Live Activity et le suivi de la dictée. Appelé une fois au lancement.
    func start(_ store: FondationStoreViewModel) {
        self.store = store
        MSDictationLaunch.install() // normally done by the app delegate already
        // A draft that did not survive the last run no longer holds its takes: they come back as saved.
        DictationDraftTakes.shared.reconcile { Self.holdsText($0) }
        finishHold.onExpire = { [weak self] in self?.lastMessage = "Saved, transcribes when you open Fondation" }
        journal.removeSilent(olderThan: 3 * 86_400) // nothing was heard: a tap by mistake
        refreshSaved()
        clock.returned(now: .now)
        front = front ?? NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.appOpened() }
        }
        loop?.cancel()
        loop = Task { [weak self] in
            while !Task.isCancelled {
                self?.tick()
                try? await Task.sleep(for: .milliseconds(400))
            }
        }
    }

    /// At launch: the words of the takes under `key` are still in a draft or in a message. One that the host refused gives
    /// its takes back with its text when its chat opens.
    private static func holdsText(_ key: String) -> Bool {
        let outbox = MessageOutbox.shared
        if key.hasPrefix(DictationDraftTakes.message("")) {
            return !outbox.rejected.isEmpty || outbox.messages.contains { DictationDraftTakes.message($0.runId ?? $0.id) == key }
        }
        guard key.hasPrefix("draft:") else { return ComposerDraftStore.shared.hasDraft(key) }
        return MobilePendingTasks.shared.draftText(projectId: MobileVoiceKey.projectId(ofDraft: key)) != nil
    }

    /// "Make issues" for the last take of a thread (#19): its text with `[mm:ss]` markers.
    struct IssuesOffer: Equatable { let threadId: String; let label: String; let marked: String }
    private(set) var issuesOffer: IssuesOffer?

    /// Juste avant une prise : la Live Activity précédente (« Transcribed ») laisse la place.
    func willStart() {
        lastWarning = nil; issuesOffer = nil; stopAsked = false
        if activity != nil { endActivity(session) } // each take has its own, named after its chat
        dismissEnd()
    }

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
                                          provider: thread?.providerInstanceId, model: nil)
        lastMessage = store.isConnected ? "Sent to \(o.label): issue drafts come first" : "Will send to \(o.label) when connected"
        Task { await MobileThreadOutbox.shared.flush(host: store) }
    }

    func dismissIssues() { issuesOffer = nil }

    /// Stop was asked (button, Live Activity): the process stays alive until the text is final.
    func holdWhileFinishing() { stopAsked = true; finishHold.begin() }

    /// Follows each phase of a take at once, not at the next `tick`: iOS refuses an activity asked for after the app
    /// left the front, and suspends an app soon after its microphone is gone (#19).
    private func watchPhase() {
        let s = session
        withObservationTracking { _ = s.phase } onChange: { [weak self] in
            // Called just before the change, on the main actor like every change of the session. A take that ends by
            // itself has its reason in `notice` at this instant; the transcription may replace it right after.
            let reason = MainActor.assumeIsolated { s.phase == .recording ? s.notice : nil }
            Task { @MainActor in
                guard let self else { return }
                self.watchPhase()
                if s.phase == .finishing, !self.stopAsked, let reason = reason ?? s.notice { self.takeEnded(reason) }
                self.tick()
            }
        }
    }

    /// Away, the activity lights up with the reason. In the app, or with no activity: the same signal as a silent mic.
    private func takeEnded(_ reason: String) {
        setEndReason(reason)
        guard activity == nil || !away else { return }
        Haptics.error()
        AudioServicesPlayAlertSound(SystemSoundID(kSystemSoundID_Vibrate))
        AccessibilityNotification.Announcement(FondationDictationText.ended(reason)).post()
    }

    /// The banner was closed, or a new take starts: the Lock Screen stops saying it too.
    func dismissEnd() {
        setEndReason(nil)
        Task.detached {
            for a in Activity<FondationDictationAttributes>.activities where a.content.state.status == "stopped" {
                await a.end(nil, dismissalPolicy: .immediate)
            }
        }
    }

    private func setEndReason(_ reason: String?) {
        endReason = reason
        UserDefaults.standard.set(reason, forKey: Self.endReasonKey)
    }

    private var away: Bool { UIApplication.shared.applicationState != .active }

    /// `now`: a test does not wait for the next try of a saved take.
    func tick(now: Date = .now) {
        let s = session
        if s.phase == .finishing { finishHold.begin() } else if s.phase == .idle, finishHold.isHeld, activity == nil { finishHold.end() }
        syncActivity(s)
        let connected = store?.isConnected ?? false
        // Fin d'une prise : la dictée gardée sans texte rejoint la liste « Transcribe / Retry ».
        if s.phase == .idle && lastPhase != .idle {
            refreshSaved()
            // What it missed is asked for once more, unless its engine is the one of a Mac that is away.
            if let id = s.recordingId, connected || s.engine == .apple || s.engine == .cloud { clock.ended(id, now: now) }
        }
        lastPhase = s.phase
        // Alerte micro : tout de suite, avec un retour haptique (aussi en arrière-plan : vibration).
        if let w = s.micWarning, w != lastWarning {
            Haptics.error()
            AudioServicesPlayAlertSound(SystemSoundID(kSystemSoundID_Vibrate))
        }
        lastWarning = s.micWarning
        // Retour du Mac ou du réseau : nouvel essai des dictées dont la transcription a échoué. The take in progress is
        // told too: it says so in one calm line, and sends its missed segments again on the return (#18).
        let back = clock.links(connected: connected, returns: networkReturns(), now: now)
        if connected != wasConnected || (connected && back) {
            s.connectionChanged(connected, environment: connected ? MobileDictation.shared.backends.environment : nil)
        }
        wasConnected = connected
        let seen = voice.onScreen, opened = seen.subtracting(lastOnScreen)
        lastOnScreen = seen
        if !opened.isEmpty { chatsOpened(opened, connected: connected, now: now) }
        if clock.takesAll(now: now) {
            startAgain()
            recoverAll(now: now)
        } else {
            let due = clock.due(now: now, away: moving)
            if !due.isEmpty { recoverAll(only: due, now: now) }
        }
    }

    // MARK: Live Activity

    func status(_ s: DictationSession) -> String? {
        switch s.phase {
        // Le point rouge n'apparaît qu'une fois le micro confirmé (premier tampon non nul), sinon alerte.
        case .recording: s.isPaused ? "paused" : s.micWarning != nil ? "warning" : s.micConfirmed ? "recording" : "starting"
        case .preparing: stopAsked ? "transcribing" : "starting"
        case .finishing: endReason == nil ? "transcribing" : "stopped"
        // A start that fails goes straight to idle: its reason is said once before the activity ends.
        case .idle: activity != nil && reason(s) != nil && lastState?.status != "stopped" ? "stopped" : nil
        }
    }

    /// Why the take is over: `endReason`, or the error of a start that failed once the person had left. In the app,
    /// also under the alert that asks for the microphone, the composer shows that error.
    private func reason(_ s: DictationSession) -> String? {
        if let endReason { return endReason }
        guard UIApplication.shared.applicationState == .background, s.phase == .idle, s.recordingStartedAt == nil else { return nil }
        return s.error.flatMap { MobileVoiceError(rawValue: $0.rawValue)?.shortLabel }
    }

    private func syncActivity(_ s: DictationSession) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        guard let status = status(s) else {
            // An activity that ends leaves the Dynamic Island: the reason it just lit up with stays there some seconds.
            if s.phase == .idle, activity != nil, Date().timeIntervalSince(alertedAt) > 6 { endActivity(s) }
            return
        }
        let level = Double(s.levels.suffix(4).max() ?? 0)
        // The clock shows recorded time: paused time is skipped, and the clock stops during a pause.
        let started = s.recordingStartedAt.map { $0.addingTimeInterval(s.pausedTotal) } ?? lastState?.startedAt ?? .now
        var state = FondationDictationAttributes.ContentState(
            status: status, startedAt: started,
            level: (level * 10).rounded() / 10, segments: s.pendingSegments,
            message: status == "stopped" ? reason(s) : status == "paused" || status == "warning" ? (s.micWarning ?? s.notice) : nil)
        state.pausedAt = status == "paused" ? s.pausedSince : nil
        state.takeId = s.recordingId?.uuidString
        // Past this date with no update, the activity says that the recording stopped (a kill, #19).
        let stale = FondationDictationFreshness.staleDate(status, pausedAt: state.pausedAt, maxPause: s.maxPauseSeconds, now: .now)
        if activity == nil {
            let attrs = FondationDictationAttributes(label: MSGlobalVoice.shared.label ?? "Dictation")
            activity = try? Activity.request(attributes: attrs, content: ActivityContent(state: state, staleDate: stale))
            lastState = state
            lastStale = stale
            lastPush = .now
            return
        }
        // Changement d'état : tout de suite. Niveau seul : au plus une mise à jour par seconde.
        // iOS limits the updates: the level goes only while the activity can be seen, and every update carries the date.
        let changed = state.status != lastState?.status || state.segments != lastState?.segments || state.message != lastState?.message
            || state.startedAt != lastState?.startedAt
        guard changed || FondationDictationFreshness.mustRenew(stale, sent: lastStale)
            || (away && state.level != lastState?.level && Date().timeIntervalSince(lastPush) >= 1) else { return }
        let alert = away && status == "stopped" && lastState?.status != "stopped"
            ? AlertConfiguration(title: "\(FondationDictationText.headline(status))", body: "\(state.message ?? "")", sound: .default) : nil
        if alert != nil { alertedAt = .now; finishHold.begin() } // until `endActivity`
        lastState = state
        lastStale = stale
        lastPush = .now
        let id = activity?.id
        Task.detached { await Self.find(id)?.update(ActivityContent(state: state, staleDate: stale), alertConfiguration: alert) }
    }

    private func endActivity(_ s: DictationSession) {
        // A take whose text is ready (`transcribed`) is done: its audio only waits for the draft to take it.
        let kept = s.recordingId.map { id in journal.pending().contains { $0.id == id && $0.state != .transcribed } } ?? false
        // Cancelled, or never started: no audio and no text to announce.
        let empty = s.recordingStartedAt == nil || (s.recordingId == nil && s.text.isEmpty)
        let end = FondationDictationEnd(reason: reason(s), empty: empty, kept: kept, away: away)
        let final = FondationDictationAttributes.ContentState(status: end.status, startedAt: lastState?.startedAt ?? .now, message: end.message)
        let id = activity?.id
        activity = nil
        lastState = nil
        lastStale = nil
        alertedAt = .distantPast
        let hold = finishHold
        Task {
            await Self.find(id)?.end(ActivityContent(state: final, staleDate: nil),
                                     dismissalPolicy: end.stays > 0 ? .after(.now.addingTimeInterval(end.stays)) : .immediate)
            hold.end() // the text is final and the Live Activity says so: iOS may suspend the app now
        }
        refreshSaved()
    }

    nonisolated private static func find(_ id: String?) -> Activity<FondationDictationAttributes>? {
        Activity<FondationDictationAttributes>.activities.first { $0.id == id }
    }

    // MARK: Dictées enregistrées

    /// The take in progress.
    private var current: UUID? { session.phase == .idle ? nil : session.recordingId }
    /// Takes whose words are between two places: they wait for their draft (`voice.pending`), or are in a message that
    /// the host does not have yet. Nothing can join them there.
    private var moving: Set<UUID> { waiting.union(takes.onTheirWay) }
    private var waiting: Set<UUID> { Set(voice.pending.values.joined().compactMap(\.take)) }
    /// Its first words are in a draft, or in a message.
    func holds(_ id: UUID) -> Bool { takes.ids.contains(id) }
    private func chat(_ id: String) -> ThreadSummary? {
        ((store?.shell?.activeThreads ?? []) + (store?.settledThreads ?? [])).first { $0.id == id }
    }

    func refreshSaved() {
        // Words found by a retry have arrived in their draft: they are not given again after a kill.
        for id in handing.subtracting(waiting) {
            handing.remove(id)
            journal.update(id) { $0.deliveredAt = .now }
        }
        let list = MSSavedTakes.listed(journal.pending(), away: moving.union(current.map { [$0] } ?? []), held: takes.ids)
        if list != saved { saved = list }
        if session.phase == .idle {
            if readTake != session.recordingId { readTake = session.recordingId }
            session.endIsRead()
        }
    }

    // MARK: From zero again (#18)

    /// The app is back in front: the same as the return of a link.
    func appOpened(now: Date = .now) { clock.returned(now: now) }

    /// The takes of a chat that opens are asked for at once. Without the Mac, it gets the time of any return first.
    private func chatsOpened(_ keys: Set<String>, connected: Bool, now: Date) {
        let ids = startAgain { [self] take in target(take).map(keys.contains) == true }
        guard !ids.isEmpty else { return }
        if connected { clock.postpone(ids, now: now) } else { clock.returned(now: now) }
    }

    /// Their lines come back too, calm again.
    @discardableResult
    private func startAgain(_ wanted: (DictationRecording) -> Bool = { _ in true }) -> Set<UUID> {
        let ids = journal.startAgain(wanted)
        hidden.subtract(ids)
        refreshSaved()
        return ids
    }

    // MARK: What the composer of a chat says (MobileDictationNotes.swift)

    private func takes(of key: String) -> [DictationRecording] {
        saved.filter { MSSavedTakes.target(of: $0, held: takes.held, onTheirWay: takes.onTheirWay) == key }
    }

    /// What became of the takes of the draft `key`.
    func after(_ key: String, connected: Bool) -> DictationAfterStop? {
        DictationAfterStop.of(takes(of: key).filter { !hidden.contains($0.id) }, held: takes.ids, transcribing: transcribing, connected: connected)
    }

    /// The takes that a composer on screen speaks of. `speaks`: it says something now.
    func said(_ speaks: (String) -> Bool) -> Set<UUID> {
        Set(voice.onScreen.filter(speaks).flatMap { takes(of: $0) }.filter { $0.state != .transcribed && !hidden.contains($0.id) }.map(\.id))
    }

    func waits(_ take: DictationRecording, connected: Bool) -> Bool { take.waits(held: takes.ids, transcribing: transcribing, connected: connected) }

    /// The line of a failed take is closed.
    func hide(_ id: UUID) {
        hidden.insert(id)
        clearError(of: id)
    }

    private func isOnScreen(_ take: DictationRecording) -> Bool { target(take).map(voice.onScreen.contains) == true }

    /// The words of a take go from a draft to a message, then to the host: the list follows at once.
    private func watchTakes() {
        let takes = takes, voice = voice
        withObservationTracking { _ = takes.held; _ = voice.pending } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.watchTakes()
                self.followMessages()
                self.refreshSaved()
            }
        }
    }

    /// The first message of a new chat took a take along: what a retry finds later is for that chat, not for the next
    /// new chat of the project.
    private func followMessages() {
        for m in outbox.messages {
            for id in takes.held[DictationDraftTakes.message(m.runId ?? m.id)] ?? [] where journal.recording(id)?.originKey != m.threadId {
                let title = chat(m.threadId)?.title ?? m.create?.title ?? ""
                journal.update(id) { $0.originKey = m.threadId; if !title.isEmpty { $0.originLabel = title } }
            }
        }
    }

    /// Transcrit une dictée enregistrée et insère le texte dans son brouillon, à la demande (bouton).
    func transcribe(_ id: UUID) {
        asked.insert(id)
        hidden.remove(id)
        enqueue([id])
    }

    /// One take after the other, the oldest first: the words of several takes arrive in the order they were said (#18).
    /// One that fails does not stop the next ones.
    private func enqueue(_ ids: Set<UUID>) {
        transcribing.formUnion(ids)
        guard !working else { return }
        working = true
        Task {
            while let take = journal.pending().first(where: { transcribing.contains($0.id) }) {
                recoveryHold.begin() // one for them all, asked for again when iOS took it back
                await recover(take)
                transcribing.remove(take.id)
                asked.remove(take.id)
                refreshSaved()
            }
            transcribing = []
            asked = []
            working = false
            recoveryHold.end()
        }
    }

    private func recover(_ take: DictationRecording) async {
        let id = take.id, held = holds(id)
        guard !moving.contains(id) else { clock.postpone([id], now: .now); return }
        guard !(held && MSSavedTakes.isWhole(take)) else { clearError(of: id); return }
        do {
            var found = take
            // Text already written (app killed before the draft took it): no second transcription.
            if take.state != .transcribed || (take.text ?? "").isEmpty {
                found = try await Self.retry(take, journal, .load(), MobileDictation.shared.backends, engines: engines)
            }
            clearError(of: id)
            let gone = await isGone(target(found))
            guard transcribing.contains(id) else { return } // deleted meanwhile
            let key = target(found) // the draft may have become a message during the question
            if let key, !gone { return hand(found, to: key, held: held) }
            // No draft to receive it: the text stays in Saved dictations, and is on the clipboard of the person who asked.
            guard asked.contains(id) else { return }
            copy(found.fullText)
            guard let key else { lastMessage = "Copied to the clipboard"; return }
            lastMessage = "\(key.hasPrefix("draft:") ? "Project" : "Chat") deleted, copied to the clipboard"
        } catch DictationRecovery.Failure.noSpeech {
            if asked.contains(id) { lastMessage = "No words found, the audio is kept" }
        } catch {
            guard transcribing.contains(id) else { return }
            if let wait = journal.nextTry(id, after: take.attempts, linked: store?.isConnected == true, held: holds(id)) {
                clock.unreachable(id, wait: wait, now: .now)
                if !asked.contains(id) { return } // the line or the banner says it already
            }
            guard asked.contains(id) || !waits(journal.recording(id) ?? take, connected: false), !isOnScreen(take) else { return }
            lastMessage = "Couldn\u{2019}t transcribe yet, the audio is kept"
        }
    }

    /// The take with the words found, read at once, not when the main actor is free: the message that holds its first
    /// words can reach the host at that moment, and the take then leaves the journal.
    nonisolated private static func retry(_ take: DictationRecording, _ journal: DictationJournal, _ settings: DictationSettings,
                                          _ backends: DictationBackends, engines: (@MainActor (UUID) async throws -> String)?) async throws -> DictationRecording {
        var found = take
        if let engines { found.text = try await engines(take.id) } else {
            found.text = try await DictationRecovery.transcribe(take.id, journal: journal, settings: settings, backends: backends)
        }
        if let now = journal.recording(take.id) { return now }
        found.pieces = nil; found.replaces = nil // nothing but the new words is left to give
        return found
    }

    /// Where the words of a take go now: its draft can have moved, or left in a message, since the take was read.
    private func target(_ take: DictationRecording) -> String? {
        followMessages()
        var take = take
        if let now = journal.recording(take.id) { take.originKey = now.originKey }
        return MSSavedTakes.target(of: take, held: takes.held, onTheirWay: takes.onTheirWay)
    }

    /// The audio stays until the text leaves the draft (sent or cleared), as for a live take (#18). `held`: a draft had
    /// the first words of the take when it was tried again.
    private func hand(_ take: DictationRecording, to key: String, held: Bool) {
        var take = take
        if held {
            take.sentAt = take.sentAt ?? .now // in this copy only: wherever these words are now, they are not added again
            handing.insert(take.id)
        }
        voice.deliver(take, to: key)
        let name = (key == take.originKey ? take.originLabel : chat(key)?.title) ?? ""
        lastMessage = "Added to \(name.isEmpty ? "the draft" : name)"
    }

    /// The microphone says that this take failed: not once its words are found, or its audio thrown away.
    private func clearError(of id: UUID) {
        if session.error != nil, session.recordingId == id { session.dismissError() }
    }

    /// Nothing can open the draft `key` any more: its chat, or the project of its new chat, was deleted.
    private func isGone(_ key: String?) async -> Bool {
        guard let key else { return false }
        if let askIfGone { return await askIfGone(key) }
        guard let store, store.isConnected else { return false }
        let elsewhere = MobileEnvironmentStore.shared.saved.count > 1
        if key.hasPrefix("draft:") {
            guard let project = MobileVoiceKey.projectId(ofDraft: key), project != Project.noProjectId, !elsewhere,
                  !store.shellIsStale, let shell = store.shell else { return false }
            return !shell.projects.contains { $0.id == project } && MobilePendingTasks.shared.draftText(projectId: project) == nil
        }
        let shown = chat(key) != nil || store.currentPage?.thread.id == key
        let known = shown || store.isThreadArchived(key) || store.isCreating(key) || outbox.has(key)
        guard !known, !elsewhere else { return false } // no need to ask
        let page = store.baseURL.appendingPathComponent("api/threads").appendingPathComponent(key)
        var request = URLRequest(url: page.appending(queryItems: [URLQueryItem(name: "limit", value: "1")]))
        request.timeoutInterval = 5
        let (status, body) = await DaemonClient.shared.statusAndData(for: request)
        return MSSavedTakes.isGone(known: known, elsewhere: elsewhere, answer: (status, String(decoding: body, as: UTF8.self)))
    }

    /// "Retry" on the error line. A failed transcription has its audio: that audio is transcribed again,
    /// never a new recording in its place (#18). Any other error starts a new take, for the draft on screen
    /// (`record`): the one that failed can belong to another chat (#19).
    func retryAfterError(record: () -> Void) {
        let d = MobileDictation.shared
        guard d.error == .transcriptionFailed, let id = d.session.recordingId, journal.recording(id) != nil else { record(); return }
        d.dismissError()
        transcribe(id)
    }

    /// Suppression demandée par l'utilisateur.
    func delete(_ id: UUID) {
        journal.remove(id)
        transcribing.remove(id)
        asked.remove(id)
        clearError(of: id)
        refreshSaved()
    }

    /// Transcribes every saved take that needs it, or `only` these, with no tap (#19 G9). A take whose text is ready is
    /// never put in a draft on its own (the draft may already hold it): it waits in Saved dictations.
    func recoverAll(only: Set<UUID>? = nil, now: Date = .now) {
        refreshSaved()
        let planned = journal.recoveryPlan(maxAttempts: MSSavedTakes.maxAttempts).transcribe
        let ids = MSSavedTakes.toRetry(journal.pending(), planned: planned, held: takes.ids, busy: transcribing.union(current.map { [$0] } ?? []))
            .filter { only?.contains($0) != false }
        clock.postpone(ids.intersection(moving), now: now)
        let ready = ids.subtracting(moving)
        guard !ready.isEmpty else { return }
        // Said when an engine can be reached, and by the composer of the take when it is on screen.
        let away = store?.isConnected != true
        let told = journal.pending().filter { ready.contains($0.id) && !isOnScreen($0) && !waits($0, connected: !away) }.count
        if told > 0 { lastMessage = told == 1 ? "Transcribing a recovered dictation" : "Transcribing \(told) recovered dictations" }
        enqueue(ready)
    }

    func dismissMessage() { lastMessage = nil }
}

/// Bannières de dictée au-dessus de l'app : fin d'une prise, micro qui ne capte rien, dictées enregistrées. Aucun
/// contrôle d'enregistrement ici (#10) : la pause et sa reprise sont dans le compositeur.
struct MSDictationLiveBanners: ViewModifier {
    let store: FondationStoreViewModel
    var notices = NoticeCenter.shared
    @State private var live = MSDictationLive.shared
    @State private var dictation = MobileDictation.shared
    @State private var showSaved = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var textSize

    /// A request (NoticeSurfaceHost) has the same place, and someone waits for its answer: it goes first. A dictation keeps what
    /// it has to say until then.
    static func waits(for notices: NoticeCenter) -> Bool { !notices.inboxPresented && !notices.appBook.banners.isEmpty }

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                VStack(spacing: 6) {
                    if !Self.waits(for: notices) {
                        if let reason = live.endReason {
                            banner(icon: "exclamationmark.triangle.fill", text: FondationDictationText.ended(reason), tint: .orange) {
                                Button { live.dismissEnd() } label: { Image(systemName: "xmark") }
                                    .accessibilityLabel("Dismiss")
                            }
                        }
                        if dictation.session.phase == .recording, let w = dictation.session.micWarning {
                            banner(icon: "mic.slash.fill", text: w, tint: .orange) { EmptyView() }
                                .accessibilityAddTraits(.isStaticText)
                        }
                        if let saved = MSSavedTakes.banner(offered, waits: { live.waits($0, connected: store.isConnected) }), dictation.session.phase == .idle {
                            banner(icon: saved.calm ? "waveform" : "waveform.badge.exclamationmark", text: saved.text, tint: saved.calm ? .secondary : FStyle.accentAuto) {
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
                            // Several takes: one message follows the other, each for its own 4 s.
                            .task(id: m) { try? await Task.sleep(for: .seconds(4)); if !Task.isCancelled { live.dismissMessage() } }
                        }
                    }
                }
                .padding(.horizontal, 12)
                .animation(MobileMotion.snappy, value: dictation.session.micWarning)
                .animation(MobileMotion.snappy, value: offered.count)
                .animation(MobileMotion.snappy, value: Self.waits(for: notices))
                .animation(MobileMotion.snappy, value: live.endReason)
                .underMobileHeader()
            }
            .sheet(isPresented: $showSaved) { MSSavedDictationsSheet() }
            .onReceive(NotificationCenter.default.publisher(for: MSDictationLaunch.openReview)) { _ in showSaved = true }
            .task { live.start(store) }
    }

    private var offered: [DictationRecording] {
        MSSavedTakes.offered(live.saved, transcribing: live.transcribing, said: live.said { MobileDictationNote.now($0, store) != nil })
    }

    private func banner<A: View>(icon: String, text: String, tint: Color, @ViewBuilder action: () -> A) -> some View {
        // The largest sizes: the words on the whole width, the action under them.
        let large = textSize.isAccessibilitySize
        let layout = large ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            HStack(spacing: 8) {
                Image(systemName: icon).foregroundStyle(tint)
                Text(text).textFont(13, weight: .medium).lineLimit(large ? 4 : 2)
                Spacer(minLength: 4)
            }
            action()
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .transition(reduceMotion ? .opacity : .offset(y: -10).combined(with: .opacity)) // from the top edge it would travel over Back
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
                Text("This recording can't be recovered after deletion.")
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
        case .failed where live.waits(r, connected: true): return "\(len) · \(when) · waits for the connection"
        case .failed where r.lastError == "partial": return "\(len) · \(when) · partly transcribed" + (live.holds(r.id) ? ", text in the draft" : "")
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
