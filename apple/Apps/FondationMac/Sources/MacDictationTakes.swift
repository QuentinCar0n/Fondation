import FondationKit
import Observation
import SwiftUI

/// Dictations of the Mac that still wait for a draft (#18). Every take is written to the app's own journal
/// while the person speaks. A take whose transcription failed is tried again when the connection is back, and
/// its words go to the draft it was made for. A take cut by a crash is never added on its own: the composer
/// offers it in one line, with Add and Discard.
@MainActor
@Observable
final class MacDictationTakes {
    static let shared = MacDictationTakes()

    /// Takes with no draft yet, oldest first: the composer shows the first one.
    private(set) var saved: [DictationRecording] = []
    private(set) var transcribing: Set<UUID> = []
    @ObservationIgnored private let held = DictationDraftTakes.shared
    var journal: DictationJournal { held.journal }
    @ObservationIgnored private weak var store: FondationStoreViewModel?
    /// Take in progress, if any: never offered, told when the connection changes.
    @ObservationIgnored private weak var session: DictationSession?
    /// Takes an earlier run of the app left: they wait for a click.
    @ObservationIgnored private var fromEarlierRun: Set<UUID> = []
    /// Puts a take in the draft it was made for, on screen or not.
    @ObservationIgnored private var insert: ((DictationRecording) -> Void)?
    @ObservationIgnored private var wasConnected = false

    /// Called when the main window appears. The first call of a run seals what a crash cut.
    func attach(_ store: FondationStoreViewModel, holdsText: (String) -> Bool, insert: @escaping (DictationRecording) -> Void) {
        self.insert = insert
        guard self.store == nil else { return }
        self.store = store
        journal.sealInterrupted()
        held.reconcile(holdsText: holdsText)
        fromEarlierRun = Set(journal.pending().map(\.id))
        refresh()
        watchConnection()
    }

    /// A take starts: its journal, and the draft that gets its words.
    func prepare(_ session: DictationSession, key: String, label: String) {
        self.session = session
        session.journal = journal
        session.originKey = key
        session.originLabel = label
    }

    /// The take ended and its words, if any, are in the draft `key`.
    func ended(_ session: DictationSession) {
        if let key = session.originKey { held.holdEnded(session, in: key) }
        refresh()
    }

    func refresh() {
        let current = session.flatMap { $0.phase == .idle ? nil : $0.recordingId }
        let kept = held.ids
        saved = journal.pending().filter { $0.id != current && !kept.contains($0.id) && $0.seconds > 0.3 }
    }

    /// "Add" and "Retry": the words the draft misses, from the text already written or from the audio.
    func add(_ id: UUID) {
        guard !transcribing.contains(id), let store else { return }
        transcribing.insert(id)
        let journal = journal
        let origin = journal.recording(id)?.originKey
        let project = store.shell?.activeThreads.first { $0.id == origin }?.projectId
        let backends = DictationBackends(environment: EnvironmentSpeechClient(baseURL: store.baseURL), isMac: true)
        Task {
            defer { transcribing.remove(id); refresh() }
            if let r = journal.recording(id), r.state != .transcribed || (r.text ?? "").isEmpty {
                guard (try? await DictationRecovery.transcribe(id, journal: journal, settings: MacDictation.settings(projectId: project),
                                                               backends: backends)) != nil else { return }
            }
            guard let done = journal.recording(id), let insert else { return }
            insert(done)
            if let key = done.originKey { held.hold(id, in: key) }
        }
    }

    func discard(_ id: UUID) {
        journal.remove(id)
        refresh()
    }

    private func watchConnection() {
        let connected = store?.isConnected ?? false
        if connected != wasConnected {
            wasConnected = connected
            session?.connectionChanged(connected)
            if connected { retryFailed() }
        }
        withObservationTracking { _ = store?.isConnected } onChange: { [weak self] in
            Task { @MainActor in self?.watchConnection() }
        }
    }

    /// The connection is back: the takes of this run that failed are tried again, with no click.
    private func retryFailed() {
        let current = session.flatMap { $0.phase == .idle ? nil : $0.recordingId }
        let busy = transcribing.union(fromEarlierRun).union(current.map { [$0] } ?? [])
        for id in journal.recoveryPlan(excluding: busy).transcribe { add(id) }
    }
}

/// One line above the text of the composer: a dictation that waits, with its length.
struct SavedDictationLine: View {
    @Environment(\.colorScheme) private var scheme
    private let takes = MacDictationTakes.shared
    /// Draft on screen: a take made for another one says which.
    let draftKey: String

    var body: some View {
        if let take = takes.saved.first {
            let busy = takes.transcribing.contains(take.id)
            HStack(spacing: 8) {
                Image(systemName: "waveform").glyphFont(12).foregroundStyle(FStyle.fgMuted(scheme)).accessibilityHidden(true)
                Text(Self.title(take, draftKey: draftKey, busy: busy))
                    .textFont(13).foregroundStyle(FStyle.fg(scheme)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 8)
                if busy {
                    ProgressView().controlSize(.small)
                } else {
                    Button("Discard") { takes.discard(take.id) }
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
        }
    }

    static func title(_ take: DictationRecording, draftKey: String, busy: Bool) -> String {
        let what = busy ? "Transcribing \(take.clock)"
            : take.state == .failed ? "Dictation \(take.clock) not transcribed" : "Dictation \(take.clock) recovered"
        guard take.originKey != draftKey, let label = take.originLabel else { return what }
        return "\(what) · \(label)"
    }
}
