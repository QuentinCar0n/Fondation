import FondationKit
import Observation
import SwiftUI

/// Dictations of the Mac that still wait for a draft, or whose draft misses words (#18). Every take is written to the
/// app's own journal while the person speaks. A take that failed is tried again when the daemon or the network is
/// back, and once a few seconds after its end; its words go to the draft that holds it, or the one it was made for. A
/// take left by an earlier run is never added on its own: the composer offers it in one line, with Add and Discard.
@MainActor
@Observable
final class MacDictationTakes {
    static let shared = MacDictationTakes()

    /// Takes that need the person, oldest first: the composer shows the first one.
    private(set) var saved: [DictationRecording] = []
    @ObservationIgnored private let line = DictationRetryQueue()
    /// Takes in line or being transcribed, one after the other.
    var transcribing: Set<UUID> { line.ids }
    @ObservationIgnored private let held = DictationDraftTakes.shared
    var journal: DictationJournal { held.journal }
    @ObservationIgnored private weak var store: FondationStoreViewModel?
    /// Take in progress, if any: never offered, told when the connection changes.
    @ObservationIgnored private weak var session: DictationSession?
    /// Takes an earlier run of the app left: they wait for a click.
    @ObservationIgnored private var fromEarlierRun: Set<UUID> = []
    /// Takes whose turn came while their words were on their way to the host: tried once it has them.
    @ObservationIgnored private var postponed: Set<UUID> = []
    /// Takes thrown away while they were in line.
    @ObservationIgnored private var discarded: Set<UUID> = []
    /// Puts a take in a draft, on screen or not, and gives the key of that draft. Without a key: the draft on screen.
    @ObservationIgnored private var insert: ((DictationRecording, String?) -> String)?
    /// The last take was transcribed by a retry: its error is over.
    @ObservationIgnored private var recovered: (() -> Void)?
    @ObservationIgnored private var wasConnected = false
    @ObservationIgnored private var networkReturns = 0

    /// Called when the main window appears. The first call of a run seals what a crash cut.
    func attach(_ store: FondationStoreViewModel, stash: StashStore, insert: @escaping (DictationRecording, String?) -> String) {
        self.insert = insert
        guard self.store == nil else { return }
        self.store = store
        journal.sealInterrupted()
        held.reconcile { Self.holdsText($0, stash: stash) }
        journal.removeSilent(olderThan: 3 * 86_400) // nothing was heard: a click by mistake
        fromEarlierRun = Set(journal.pending().map(\.id))
        networkReturns = NetworkReturn.shared.count
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.appOpened() }
        }
        follow()
    }

    /// At launch: the words of the takes under `key` are still in a draft, a message or a stashed prompt.
    private static func holdsText(_ key: String, stash: StashStore) -> Bool {
        let outbox = MessageOutbox.shared
        if outbox.messages.contains(where: { DictationDraftTakes.message($0.runId ?? $0.id) == key }) { return true }
        // A refused message waits for its chat to open, and gives its takes back with its text then.
        if key.hasPrefix(DictationDraftTakes.message("")) { return !outbox.rejected.isEmpty }
        return ComposerDraftStore.shared.hasDraft(key) || outbox.rejected[key] != nil || stash.items.contains { StashStore.takesKey($0.id) == key }
    }

    /// A take starts: its journal, and the draft that gets its words. `recovered` runs if a retry finds them later.
    func prepare(_ session: DictationSession, key: String, label: String, recovered: @escaping () -> Void) {
        self.session = session
        self.recovered = recovered
        session.journal = journal
        session.originKey = key
        session.originLabel = label
    }

    /// The take ended and its words, if any, are in the draft `key`. What it misses is asked for once more, after the
    /// engine had a moment.
    func ended(_ session: DictationSession, in key: String) {
        held.holdEnded(session, in: key)
        refresh()
        guard let id = session.recordingId, store?.isConnected == true, retryable.contains(id) else { return }
        Task {
            try? await Task.sleep(for: .seconds(4))
            retry { $0 == id }
        }
    }

    private var current: UUID? { session.flatMap { $0.phase == .idle ? nil : $0.recordingId } }

    func refresh() {
        let list = held.toOffer(except: current)
        if list != saved { saved = list }
    }

    // MARK: What the composer of a chat says (DictationAfterStop)

    /// Only the connection is missing. A take of an earlier run waits for a click instead.
    private func waits(_ take: DictationRecording) -> Bool {
        !fromEarlierRun.contains(take.id) && take.waits(held: [], transcribing: transcribing, connected: store?.isConnected == true)
    }

    /// `chat`: the draft of the chat on screen. `field`: what its composer holds, that draft or a queued message.
    private func isOwn(_ take: DictationRecording, chat: String, field: String) -> Bool {
        take.originKey == chat || held.draftKey(of: take) == field
    }

    /// The audio of a take of this chat waits for the connection: the calm line of the recording stays.
    func waits(chat: String, field: String) -> Bool { saved.contains { isOwn($0, chat: chat, field: field) && waits($0) } }

    /// The take that asks for a click in this chat: one of its own, one an earlier run left, or one whose chat is not in
    /// the list of chats, which nobody could open to find it.
    func offered(chat: String, field: String) -> DictationRecording? {
        saved.first { take in
            guard !waits(take) else { return false }
            if isOwn(take, chat: chat, field: field) || fromEarlierRun.contains(take.id) { return true }
            guard let key = take.originKey, key != ComposerDraftStore.newThreadKey else { return take.originKey == nil }
            return store?.shell?.activeThreads.contains { $0.id == key } != true
        }
    }

    // MARK: Transcribe again

    /// "Add" and "Retry".
    func add(_ id: UUID) {
        fromEarlierRun.remove(id)
        enqueue(id, asked: true)
    }

    /// Takes worth a try with no click. The journal counts the tries: an engine that keeps failing is left alone.
    private var retryable: [UUID] {
        journal.recoveryPlan(excluding: line.ids.union(fromEarlierRun).union(current.map { [$0] } ?? [])).transcribe
    }

    private func retry(_ wanted: (UUID) -> Bool = { _ in true }) {
        let away = held.onTheirWay
        for id in retryable where wanted(id) {
            if away.contains(id) { postponed.insert(id) } else { enqueue(id, asked: false) }
        }
    }

    private func enqueue(_ id: UUID, asked: Bool) {
        guard let take = journal.recording(id), !held.holdsAll(of: take) else { return }
        line.add(id, recordedAt: take.createdAt) { [weak self] in
            defer { self?.refresh() }
            do { try await self?.work(on: id, asked: asked) } catch {
                self?.askAgain(take)
                throw error
            }
        }
    }

    /// An engine out of reach is asked again.
    private func askAgain(_ take: DictationRecording) {
        guard let wait = journal.nextTry(take.id, after: take.attempts, linked: store?.isConnected == true) else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            self?.retry { $0 == take.id }
        }
    }

    /// The words the draft misses, from the text already written or from the audio.
    private func work(on id: UUID, asked: Bool) async throws {
        guard let store, let take = journal.recording(id), !held.holdsAll(of: take) else { return }
        var words = take.text ?? ""
        if take.state != .transcribed || words.isEmpty {
            let project = store.shell?.activeThreads.first { $0.id == take.originKey }?.projectId
            let backends = DictationBackends(environment: EnvironmentSpeechClient(baseURL: store.baseURL), isMac: true)
            words = try await DictationRecovery.transcribe(id, journal: journal, settings: MacDictation.settings(projectId: project), backends: backends)
        }
        if session?.recordingId == id { recovered?() }
        let gone = await isGone(held.draftKey(of: take), store)
        // Its chat was deleted: without a click, the words stay in the line, with Add.
        guard let insert, !discarded.contains(id), asked || !gone else { return }
        // A message that arrives meanwhile takes the audio away: only the words it did not have are left to give.
        var done = take
        if let now = journal.recording(id) { done = now } else { done.text = words; done.pieces = nil; done.replaces = nil }
        let key = insert(done, gone ? nil : held.draftKey(of: done))
        held.hold(id, in: key)
        journal.update(id) { $0.deliveredAt = .now } // also for a draft that already held its first words
        if gone { ToastCenter.shared.show(.info, "Dictation added here", description: "Its chat was deleted.") }
    }

    /// Nothing can open the chat `key` any more: it was deleted. Not so for one that is settled or not loaded yet, nor
    /// for a draft with no chat of its own (new chat, queued message, stashed prompt).
    private func isGone(_ key: String?, _ store: FondationStoreViewModel) async -> Bool {
        guard let key, store.isConnected, key != ComposerDraftStore.newThreadKey, !key.contains(":") else { return false }
        let lists = (store.shell?.activeThreads ?? []) + store.settledThreads + store.archivedThreads
        let known = lists.contains { $0.id == key } || store.currentPage?.thread.id == key || store.isCreating(key) || MessageOutbox.shared.has(key)
        guard !known else { return false } // no need to ask
        let page = store.baseURL.appendingPathComponent("api/threads").appendingPathComponent(key)
        var request = URLRequest(url: page.appending(queryItems: [URLQueryItem(name: "limit", value: "1")]))
        request.timeoutInterval = 5
        let (status, body) = await DaemonClient.shared.statusAndData(for: request)
        return DictationDraftTakes.chatIsGone(known: known, status: status, body: String(decoding: body, as: UTF8.self))
    }

    func discard(_ id: UUID) {
        guard saved.contains(where: { $0.id == id }) else { return } // a draft got its words while the question was open
        if line.ids.contains(id) { discarded.insert(id) }
        journal.remove(id)
        if session?.recordingId == id { recovered?() } // no audio left to retry
        refresh()
    }

    // MARK: From zero again (#18)

    /// The app is back in front.
    private func appOpened() {
        let ids = startAgain()
        retry(ids.contains)
    }

    /// A chat opens: `chat` and `field` as in `offered`.
    func chatOpened(chat: String, field: String) {
        let ids = startAgain { self.isOwn($0, chat: chat, field: field) }
        retry(ids.contains)
    }

    /// The takes that only miss the connection have all their tries again. Those of an earlier run wait for a click.
    @discardableResult
    private func startAgain(_ wanted: (DictationRecording) -> Bool = { _ in true }) -> Set<UUID> {
        let ids = journal.startAgain { !fromEarlierRun.contains($0.id) && wanted($0) }
        if !ids.isEmpty { refresh() }
        return ids
    }

    // MARK: Follow

    /// The two links of this Mac, to its daemon and to the network, and the drafts that hold takes.
    private func follow() {
        withObservationTracking {
            _ = store?.isConnected
            _ = NetworkReturn.shared.count
            _ = held.held
        } onChange: { [weak self] in
            Task { @MainActor in self?.follow() }
        }
        let connected = store?.isConnected ?? false, returns = NetworkReturn.shared.count
        let back = (connected && !wasConnected) || returns != networkReturns
        if connected != wasConnected || (connected && back) { session?.connectionChanged(connected, environment: store.map { EnvironmentSpeechClient(baseURL: $0.baseURL) }) }
        wasConnected = connected
        networkReturns = returns
        followMessages()
        refresh()
        if back {
            startAgain()
            retry()
        }
        let arrived = postponed.subtracting(held.onTheirWay)
        postponed.subtract(arrived)
        if !arrived.isEmpty { retry(arrived.contains) }
    }

    /// A message took a take along: what a retry finds later is for the chat of that message, not for the next new
    /// chat nor the one where a stashed prompt was dictated.
    private func followMessages() {
        for m in MessageOutbox.shared.messages {
            let title = m.create?.title ?? store?.shell?.activeThreads.first { $0.id == m.threadId }?.title
            for id in held.held[DictationDraftTakes.message(m.runId ?? m.id)] ?? [] where journal.recording(id)?.originKey != m.threadId {
                journal.update(id) { $0.originKey = m.threadId; $0.originLabel = title ?? $0.originLabel }
            }
        }
    }
}

/// One line above the text of the composer: a dictation that waits, with its length.
struct SavedDictationLine: View {
    @Environment(\.colorScheme) private var scheme
    private let takes = MacDictationTakes.shared
    /// Draft on screen: a take made for another one says which.
    let draftKey: String
    /// What the field holds: that draft, or a queued message.
    let fieldKey: String
    @State private var asksDiscard = false
    /// The take of that question: another one can become the first of the line meanwhile.
    @State private var asked: UUID?

    var body: some View {
        if let take = takes.offered(chat: draftKey, field: fieldKey) {
            let busy = takes.transcribing.contains(take.id)
            HStack(spacing: 8) {
                Image(systemName: "waveform").glyphFont(12).foregroundStyle(FStyle.fgMuted(scheme)).accessibilityHidden(true)
                Text(Self.title(take, draftKey: draftKey, busy: busy))
                    .textFont(13).foregroundStyle(FStyle.fg(scheme)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 8)
                if busy {
                    ProgressView().controlSize(.small)
                } else {
                    Button("Discard") { asked = take.id; asksDiscard = true }
                        .buttonStyle(.plain).textFont(13).foregroundStyle(FStyle.fgMuted(scheme))
                    Button(take.state == .failed ? "Retry" : "Add") { takes.add(take.id) }
                        .buttonStyle(.plain).textFont(13, weight: .medium).foregroundStyle(FStyle.fg(scheme))
                }
            }
            .frame(minHeight: 24)
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .transition(.opacity)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("fd.composer.savedDictation")
            // A retry can give the take to its draft meanwhile: the question goes with it, never on to the next take.
            .modifier(DiscardDictationQuestion(asks: Binding(get: { asksDiscard && takes.saved.contains { $0.id == asked } }, set: { asksDiscard = $0 }),
                                               keep: "Keep dictation") { if let asked { takes.discard(asked) } })
        }
    }

    static func title(_ take: DictationRecording, draftKey: String, busy: Bool) -> String {
        let what = take.savedTitle(busy: busy)
        guard take.originKey != draftKey, let label = take.originLabel else { return what }
        return "\(what) · \(label)"
    }
}
