import AVFoundation
import FondationKit
import XCTest
@testable import FondationMobile

/// Raw audio (#18): a recording is a file of the app until the host has it, or until the person removes it. A new
/// `W4RawAudio` on the same folder is the next launch.
@MainActor
final class RawAudioTests: XCTestCase {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("raw-audio-\(UUID().uuidString)", isDirectory: true)
    private let suite = "raw-audio-\(UUID().uuidString)"
    private lazy var defaults = UserDefaults(suiteName: suite)!

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }

    private func launch() -> W4RawAudio { W4RawAudio(folder: folder, defaults: defaults) }

    /// What the last run left: a file, and the draft it was recorded for.
    private func leave(_ name: String, for draft: String, bytes: Int = 8) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(repeating: 1, count: bytes).write(to: folder.appendingPathComponent(name))
        var known = defaults.dictionary(forKey: W4RawAudio.waitingKey) as? [String: String] ?? [:]
        known[name] = draft
        defaults.set(known, forKey: W4RawAudio.waitingKey)
    }

    private func isOnDisk(_ name: String) -> Bool { FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path) }

    func testAFullMessageRefusesBeforeAWordIsSaid() {
        let audio = launch()
        audio.toggle(draft: "thr_a", count: AttachmentLimits.maxCount)
        XCTAssertEqual(audio.error, "You can attach up to \(AttachmentLimits.maxCount) attachments per message.")
        XCTAssertFalse(audio.recording)
    }

    /// A call takes the microphone: the clock stops, and what was said until then is attached.
    func testACallEndsTheRecordingAndKeepsIt() async throws {
        let name = "Voice message 1.aac"
        try leave(name, for: "thr_a")
        let audio = launch()
        audio.follow(name)
        func hear(_ type: AVAudioSession.InterruptionType) {
            NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: nil,
                                            userInfo: [AVAudioSessionInterruptionTypeKey: type.rawValue])
        }
        hear(.ended) // of an earlier call
        XCTAssertTrue(audio.recording)
        XCTAssertNotNil(audio.startedAt)
        XCTAssertEqual(audio.ready(for: "thr_a", count: 0, connected: true), [], "its file is still open")
        hear(.began)
        for _ in 0..<100 where audio.recording { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(audio.recording)
        XCTAssertNil(audio.startedAt)
        XCTAssertNil(audio.error)
        XCTAssertEqual(audio.ready(for: "thr_a", count: 0, connected: true), [name])
    }

    func testARecordingComesBackInItsChatUntilTheHostHasIt() throws {
        let name = "Voice message 1.aac"
        try leave(name, for: "thr_a")
        for _ in 1...2 { // an upload that never ended is offered again at each launch
            let audio = launch()
            XCTAssertEqual(audio.ready(for: "thr_b", count: 0, connected: true), [])
            XCTAssertEqual(audio.ready(for: "thr_a", count: 0, connected: false), [], "its upload would only fail")
            XCTAssertEqual(audio.ready(for: "thr_a", count: 0, connected: true), [name])
            let file = try XCTUnwrap(audio.give(name))
            XCTAssertEqual(file.filename, name)
            XCTAssertEqual(file.data.count, 8)
            XCTAssertTrue(W4RawAudio.isVoiceMessage(filename: file.filename, mime: file.mime))
            XCTAssertNil(audio.give(name), "once per launch")
            XCTAssertEqual(audio.ready(for: "thr_a", count: 0, connected: true), [])
            XCTAssertTrue(isOnDisk(name))
        }
        let last = launch()
        last.done("photo.png") // another file of the queue
        XCTAssertTrue(isOnDisk(name))
        last.done(name)
        XCTAssertFalse(isOnDisk(name))
        XCTAssertEqual(launch().ready(for: "thr_a", count: 0, connected: true), [])
    }

    func testARecordingFollowsItsDraft() throws {
        try leave("Voice message 1.aac", for: "draft:p")
        launch().move(from: "draft:p", to: "thr_new")
        let audio = launch()
        XCTAssertEqual(audio.ready(for: "draft:p", count: 0, connected: true), [])
        XCTAssertEqual(audio.ready(for: "thr_new", count: 0, connected: true), ["Voice message 1.aac"])
    }

    func testAMessageTakesNoMoreThanItsRoom() throws {
        for n in 1...3 { try leave("Voice message \(n).aac", for: "thr_a") }
        let audio = launch()
        XCTAssertEqual(audio.ready(for: "thr_a", count: AttachmentLimits.maxCount - 2, connected: true), ["Voice message 1.aac", "Voice message 2.aac"])
        XCTAssertEqual(audio.ready(for: "thr_a", count: AttachmentLimits.maxCount, connected: true), [])
    }

    /// Killed before the first sound, or the file is gone: there is nothing to give, and nothing stays behind.
    func testAnEmptyRecordingIsNotAttached() throws {
        try leave("Voice message 1.aac", for: "thr_a", bytes: 0)
        try leave("Voice message 2.aac", for: "thr_a")
        try FileManager.default.removeItem(at: folder.appendingPathComponent("Voice message 2.aac"))
        let audio = launch()
        XCTAssertEqual(audio.ready(for: "thr_a", count: 0, connected: true), ["Voice message 1.aac"])
        XCTAssertNil(audio.give("Voice message 1.aac"))
        XCTAssertFalse(isOnDisk("Voice message 1.aac"))
        XCTAssertEqual(launch().ready(for: "thr_a", count: 0, connected: true), [])
    }
}
