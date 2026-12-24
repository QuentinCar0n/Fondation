import Foundation
import os
import Testing
@testable import FondationSpeech

/// Background dictation (#19): the journal stays the source of truth until a draft has the text,
/// launch recovery, pauses, the audio session lease.
@MainActor @Suite(.serialized)
struct DictationBackgroundTests {
    private func tempRoot() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("dictation-bg-\(UUID().uuidString)", isDirectory: true)
    }

    /// A take of `seconds` of audio, left in `state`.
    private func take(_ journal: DictationJournal, seconds: Double, state: DictationRecording.State,
                      lastError: String? = nil, attempts: Int = 0, text: String? = nil) throws -> UUID {
        let rec = DictationRecording(originKey: "thread-1", originLabel: "Bug bash", language: .en)
        let w = try DictationAudioWriter(journal: journal, recording: rec)
        w.append([Float](repeating: 0.1, count: Int(seconds * 16_000)))
        w.flush()
        if state != .recording { w.close(state: state) }
        journal.update(rec.id) { $0.lastError = lastError; $0.attempts = attempts; $0.text = text }
        return rec.id
    }

    @Test func aTakeKilledWhileRecordingIsSealedAndTranscribedAtLaunch() throws {
        let root = tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let journal = DictationJournal(root: root)
        let killed = try take(journal, seconds: 2, state: .recording)
        let sealed = journal.sealInterrupted()
        #expect(sealed == [killed])
        let r = try #require(journal.recording(killed))
        #expect(r.state == .stopped)
        #expect(abs(r.seconds - 2) < 0.01)
        #expect(journal.recoveryPlan().transcribe == [killed])
        // A second launch has nothing more to seal.
        #expect(journal.sealInterrupted().isEmpty)
    }

    @Test func theTakeStillRecordingIsNeverSealed() throws {
        let root = tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let journal = DictationJournal(root: root)
        let live = try take(journal, seconds: 1, state: .recording)
        #expect(journal.sealInterrupted(except: live).isEmpty)
        #expect(journal.recording(live)?.state == .recording)
    }

    @Test func recoveryPlanSortsTakesByWhatTheyNeed() throws {
        let root = tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let journal = DictationJournal(root: root)
        let stopped = try take(journal, seconds: 1, state: .stopped)
        let failed = try take(journal, seconds: 1, state: .failed, lastError: "transcription-failed", attempts: 1)
        let partial = try take(journal, seconds: 1, state: .failed, lastError: "partial", attempts: 1, text: "half")
        let worn = try take(journal, seconds: 1, state: .failed, lastError: "transcription-failed", attempts: 6)
        let silent = try take(journal, seconds: 1, state: .failed, lastError: "no-speech", attempts: 1)
        let ready = try take(journal, seconds: 1, state: .transcribed, text: "The button does nothing")
        let tiny = try take(journal, seconds: 0.1, state: .stopped)
        let busy = try take(journal, seconds: 1, state: .stopped)
        let plan = journal.recoveryPlan(excluding: [busy])
        #expect(Set(plan.transcribe) == [stopped, failed])
        #expect(plan.ready == [ready])
        for id in [partial, worn, silent, tiny, busy] {
            #expect(!plan.transcribe.contains(id) && !plan.ready.contains(id))
        }
    }

    /// Text written to the manifest stays with its audio until the draft has it: a kill between the
    /// transcription and the draft loses nothing.
    @Test func transcribedTextSurvivesAKillBeforeTheDraft() throws {
        let root = tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let journal = DictationJournal(root: root)
        let id = try take(journal, seconds: 1, state: .stopped)
        journal.markTranscribed(id, text: "Settings crash on open")
        // "Kill": a new journal reads the disk.
        let r = try #require(DictationJournal(root: root).recording(id))
        #expect(r.state == .transcribed)
        #expect(r.text == "Settings crash on open")
        #expect(r.transcribedAt != nil)
        #expect(!journal.samples(id).isEmpty)
        #expect(DictationJournal(root: root).recoveryPlan().ready == [id])
    }

    @Test func manifestsWrittenBeforeBackgroundDictationStillDecode() throws {
        let root = tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let folder = root.appendingPathComponent(id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let old = """
        {"id":"\(id.uuidString)","createdAt":"2026-12-01T10:00:00Z","updatedAt":"2026-12-01T10:00:00Z",
         "originKey":"draft:p1","language":"fr","state":"recording","attempts":0,"seconds":3}
        """
        try Data(old.utf8).write(to: folder.appendingPathComponent("manifest.json"))
        try Data(count: 16_000 * 2).write(to: folder.appendingPathComponent("part-0000.pcm"))
        let journal = DictationJournal(root: root)
        let r = try #require(journal.recording(id))
        #expect(r.pausedAt == nil && r.deliveredAt == nil && r.transcribedAt == nil)
        #expect(journal.sealInterrupted() == [id])
        #expect(journal.recoveryPlan().transcribe == [id])
    }

    @Test func eachPauseStartsANewAudioPart() throws {
        let root = tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let journal = DictationJournal(root: root)
        let rec = DictationRecording(originKey: nil, originLabel: nil, language: .en)
        let w = try DictationAudioWriter(journal: journal, recording: rec)
        w.append([Float](repeating: 0.1, count: 8_000))
        w.markPause()
        w.markPause() // a second pause with no audio in between opens no empty part
        w.append([Float](repeating: 0.1, count: 8_000))
        w.close(state: .stopped)
        #expect(journal.partURLs(rec.id).count == 2)
        #expect(journal.samples(rec.id).count == 16_000)
        #expect(journal.recording(rec.id)?.pausedAt?.count == 2)
    }

    @Test func arbiterRefusesOtherAudioDuringADictation() {
        let arbiter = AudioSessionArbiter()
        #expect(arbiter.refusal(for: .pictureInPicture) == nil)
        let token = arbiter.acquireDictation()
        #expect(arbiter.refusal(for: .pictureInPicture) != nil)
        #expect(arbiter.refusal(for: .readAloud) != nil)
        #expect(arbiter.refusal(for: .audioRecorder) != nil)
        #expect(arbiter.refusal(for: .mediaPlayback) != nil)
        arbiter.release(token)
        #expect(arbiter.refusal(for: .readAloud) == nil)
    }

    /// The sounds and videos of a chat (#29) hear that a take begins, and leave its audio session alone.
    @Test func aDictationTellsWhatPlaysAndKeepsTheSession() {
        let arbiter = AudioSessionArbiter()
        let told = OSAllocatedUnfairLock(initialState: 0)
        let watch = NotificationCenter.default.addObserver(forName: AudioSessionArbiter.dictationBegan, object: arbiter, queue: nil) { _ in
            told.withLock { $0 += 1 }
        }
        defer { NotificationCenter.default.removeObserver(watch) }
        var changes = 0
        #expect(arbiter.unlessDictating { changes += 1 })
        let token = arbiter.acquireDictation()
        #expect(told.withLock { $0 } == 1)
        #expect(!arbiter.unlessDictating { changes += 1 })
        arbiter.release(token)
        #expect(arbiter.unlessDictating { changes += 1 })
        #expect(changes == 2)
    }

    /// A take paused longer than `maxPauseSeconds` ends by itself; its audio stays in the journal and the
    /// session gives the audio session back.
    @Test func aLongPauseEndsTheTakeAndKeepsTheAudio() async throws {
        let root = tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let source = ScriptedAudioSource.sine(seconds: 1)
        // Stand-ins for Apple: the language models of this machine play no part.
        var hardware = DictationHardware(makeSource: { source }, microphoneAllowed: { true }, speechAuthorized: { true })
        hardware.liveEngine = { ScriptedLive([], stopsAt: 60, onUpdate: $0) }
        hardware.deviceTranscriber = ScriptedEngine(.apple, online: false)
        let s = DictationSession(hardware: hardware)
        s.journal = DictationJournal(root: root)
        s.maxPauseSeconds = 0.6
        let arbiter = AudioSessionArbiter()
        s.arbiter = arbiter
        s.start(settings: DictationSettings(engine: .apple, language: .en), backends: DictationBackends(environment: nil, isMac: false)) { _, _ in }
        try await waitUntil { s.phase == .recording }
        #expect(arbiter.dictationActive)
        let id = try #require(s.recordingId)
        s.pause()
        try await waitUntil { s.isPaused }
        #expect(s.pausedSince != nil)
        try await waitUntil(timeout: 10) { s.phase == .idle }
        #expect(s.notice?.contains("dictation saved") == true)
        #expect(!arbiter.dictationActive)
        #expect(s.journal?.recording(id) != nil)
    }

    private func waitUntil(timeout: Double = 10, _ cond: () -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while !cond() {
            if Date() > end { Issue.record("timeout"); return }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
