import Foundation
import os
import Testing
@testable import FondationSpeech

/// Disk with room for `room` bytes of audio. The buffer that does not fit is written in part, as a real disk can do.
private final class SmallDisk: @unchecked Sendable {
    private let lock = NSLock()
    private var room: Int
    private var _refusals = 0
    var refusals: Int { lock.withLock { _refusals } }
    init(room: Int) { self.room = room }

    func write(_ handle: FileHandle, _ data: Data) throws {
        let fits = lock.withLock { () -> Int in
            let n = min(room, data.count)
            room -= n
            if n < data.count { _refusals += 1 }
            return n
        }
        try handle.write(contentsOf: data.prefix(fits))
        if fits < data.count { throw CocoaError(.fileWriteOutOfSpace) }
    }
}

/// #18: audio that is not on the disk is never said to be saved.
@MainActor @Suite(.serialized)
struct DictationStorageTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("dictation-storage-\(UUID().uuidString)", isDirectory: true)
    private var journal: DictationJournal { DictationJournal(root: root) }
    private func bytes(seconds: Double) -> Int { Int(seconds * 16_000) * 2 }

    // MARK: Writer

    /// The stretches of a take are found by their place in the files: nothing may come after a hole.
    @Test func theFirstRefusedWriteIsTheLast() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = SmallDisk(room: bytes(seconds: 0.6) + 1)
        let told = OSAllocatedUnfairLock(initialState: [Bool]())
        let rec = DictationRecording(originKey: "t", originLabel: nil, language: .en)
        let w = try DictationAudioWriter(journal: journal, recording: rec, write: { try disk.write($0, $1) }, onFailure: { error in
            let full = error.isDiskFull
            told.withLock { $0.append(full) }
        })
        for _ in 0..<5 { w.append([Float](repeating: 0.1, count: 4_000)) } // 0.25 s each
        w.markPause()
        w.append([Float](repeating: 0.1, count: 4_000))
        w.flush()
        #expect(w.framesWritten == 8_000 && w.hasFailed)
        #expect(disk.refusals == 1)
        #expect(told.withLock { $0 } == [true], "said once, at the first error")
        #expect(journal.samples(rec.id).count == 8_000, "the file ends where the count does")

        w.close(state: .stopped)
        let r = try #require(journal.recording(rec.id))
        #expect(r.state == .stopped && r.seconds == 0.5)
        let files = try FileManager.default.contentsOfDirectory(atPath: journal.folder(rec.id).path)
        #expect(files.sorted() == ["manifest.json", "part-0000.pcm"])
    }

    /// The next part of the audio can't be made: the same end as a refused write.
    @Test func aPartThatDoesNotOpenStopsTheCount() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let told = OSAllocatedUnfairLock(initialState: [Bool]())
        let rec = DictationRecording(originKey: "t", originLabel: nil, language: .en)
        let w = try DictationAudioWriter(journal: journal, recording: rec, partSeconds: 0.1, onFailure: { error in
            let full = error.isDiskFull
            told.withLock { $0.append(full) }
        })
        w.append([Float](repeating: 0.1, count: 1_600))
        w.flush()
        try FileManager.default.removeItem(at: root)
        w.append([Float](repeating: 0.1, count: 3_200))
        w.flush()
        #expect(w.framesWritten == 1_600 && w.hasFailed)
        #expect(told.withLock { $0 } == [false])
    }

    @Test func aFullDiskIsRecognizedInEveryError() {
        #expect(CocoaError(.fileWriteOutOfSpace).isDiskFull)
        #expect(POSIXError(.ENOSPC).isDiskFull && POSIXError(.EDQUOT).isDiskFull)
        let wrapped = NSError(domain: NSCocoaErrorDomain, code: CocoaError.Code.fileWriteUnknown.rawValue,
                              userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))])
        #expect(wrapped.isDiskFull)
        #expect(!CocoaError(.fileNoSuchFile).isDiskFull && !POSIXError(.EACCES).isDiskFull)
    }

    // MARK: Take

    /// The words of the engine still arrive, and the line does not say that the audio is saved.
    @Test func theTakeGoesOnAndTheLineSaysIt() async throws {
        let disk = SmallDisk(room: bytes(seconds: 9))
        let take = StagedTake(DictationNoLossTests.speech([0.1, 0.3, 0.6])) {
            $0.segmentEngines = [ScriptedEngine()]
            $0.writeAudio = { try disk.write($0, $1) }
        }
        defer { take.clean() }
        take.start(.local)
        try await take.record()
        try await take.wait("line") { take.session.trouble == .storage(full: true) }
        take.session.connectionChanged(false)
        #expect(take.session.trouble == .storage(full: true), "the most serious one")
        #expect(try await take.stop() == "One. Two. Three.")
        #expect(take.session.trouble == nil && take.session.error == nil)
        #expect(take.kept?.state == .transcribed)
    }

    /// The engine misses segments that the disk does not have either: they are asked for again from memory.
    @Test func audioThatIsInNoFileIsKeptUntilTheStop() async throws {
        let disk = SmallDisk(room: bytes(seconds: 9)), engine = ScriptedEngine(online: false)
        let take = StagedTake(DictationNoLossTests.speech([0.1, 0.3, 0.6])) {
            $0.segmentEngines = [engine]
            $0.writeAudio = { try disk.write($0, $1) }
        }
        defer { take.clean() }
        take.start(.local)
        try await take.record()
        try await take.wait("each word was tried") { engine.tried >= 3 }
        engine.online = true
        #expect(try await take.stop() == "One. Two. Three.")
    }

    /// The engine stays away: the take says that words are lost, and a retry only looks for audio that exists.
    @Test func whatTheDiskRefusedIsNotSaidToBeSaved() async throws {
        let disk = SmallDisk(room: bytes(seconds: 9)), engine = ScriptedEngine(online: false)
        let take = StagedTake(DictationNoLossTests.speech([0.1, 0.3, 0.6])) {
            $0.segmentEngines = [engine]
            $0.writeAudio = { try disk.write($0, $1) }
        }
        defer { take.clean() }
        take.start(.local)
        try await take.record()
        let text = try await take.stop()
        #expect(text.isEmpty && take.session.error == .transcriptionFailed)
        #expect(take.session.notice == "Some words could not be transcribed")
        let kept = try #require(take.kept)
        #expect(kept.missingPieces.count == 2, "the third one is in no file")
        #expect(abs((kept.missingPieces.last?.end ?? 0) - kept.seconds) < 0.001, "the second one ends with the file")
        engine.online = true
        #expect(try await take.retry(engine) == "One. Two.")
    }

    /// Not one buffer was saved and no engine answered: a retry would find nothing, so nothing stays in the journal.
    @Test func aTakeWithNoAudioOnTheDiskLeavesNoEntry() async throws {
        let disk = SmallDisk(room: 0)
        let take = StagedTake(DictationNoLossTests.speech([0.1])) {
            $0.segmentEngines = [ScriptedEngine(online: false)]
            $0.writeAudio = { try disk.write($0, $1) }
        }
        defer { take.clean() }
        take.start(.local)
        try await take.record()
        try await take.stop()
        #expect(take.text == "" && take.session.error == .transcriptionFailed)
        #expect(take.session.notice == "Some words could not be transcribed")
        #expect(take.journal.pending().isEmpty)
    }

    /// Nothing can be written at all, from the start.
    @Test func aJournalThatDoesNotOpenIsSaidToo() async throws {
        let take = StagedTake(DictationNoLossTests.speech([0.1])) { $0.segmentEngines = [ScriptedEngine()] }
        take.session.journal = DictationJournal(root: URL(fileURLWithPath: "/dev/null/takes"))
        take.start(.local)
        try await take.record()
        #expect(take.session.trouble == .storage(full: false))
        #expect(take.session.recordingId == nil)
        #expect(try await take.stop() == "One.")
    }

    // MARK: Texts

    @Test func eachLineSaysOnlyWhatIsTrue() {
        let saved: [DictationTrouble] = [.connection(saved: true), .engine]
        let lost: [DictationTrouble] = [.connection(saved: false), .storage(full: true), .storage(full: false)]
        #expect(saved.allSatisfy { $0.line.contains("audio is saved") && $0.message.contains("audio is saved") })
        #expect(!lost.contains { $0.line.contains("audio is saved") || $0.message.contains("audio is saved") })
        #expect(Set((saved + lost).map(\.symbol)).count == 3)
    }
}
