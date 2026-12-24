import FondationKit
import XCTest
@testable import FondationMobile

/// The upload queue tells the raw recording that the host has it, and only then does its file go (#18).
@MainActor
final class RawAudioUploadTests: XCTestCase {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("raw-upload-\(UUID().uuidString)", isDirectory: true)
    private let suite = "raw-upload-\(UUID().uuidString)"
    private lazy var defaults = UserDefaults(suiteName: suite)!
    private let voiceFile = "Voice message 1.aac"
    private var drafts: [String] = []
    /// No engine answers there.
    private let away = FondationStoreViewModel(baseURL: URL(string: "http://127.0.0.1:9")!)

    override func tearDown() async throws {
        for d in drafts { ComposerDraftStore.shared.save(d, .init(text: "")) }
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }

    private func draft() -> String {
        drafts.append("thr_test_\(UUID().uuidString)")
        return drafts[drafts.count - 1]
    }

    /// A recording that ended in `draft`, taken by its upload queue.
    private func recorded(in draft: String) throws -> (audio: W4RawAudio, queue: MobileScreensUploadQueue, file: MobileIncomingFile) {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 8).write(to: folder.appendingPathComponent(voiceFile))
        defaults.set([voiceFile: draft], forKey: W4RawAudio.waitingKey)
        let audio = W4RawAudio(folder: folder, defaults: defaults)
        return (audio, MobileScreensUploadQueue(draft: draft, audio: audio), try XCTUnwrap(audio.give(voiceFile)))
    }

    private var isOnDisk: Bool { FileManager.default.fileExists(atPath: folder.appendingPathComponent(voiceFile).path) }
    /// The chats where the next launch offers it.
    private func offered(in draft: String) -> Bool {
        W4RawAudio(folder: folder, defaults: defaults).ready(for: draft, count: 0, connected: true) == [voiceFile]
    }

    private func json(_ hash: String, _ file: String) -> String { #"{"hash_blake3":"\#(hash)","filename":"\#(file)","mime":"audio/aac","size_bytes":8}"# }
    private func ref(_ hash: String, _ file: String) throws -> AssetRef { try JSONDecoder().decode(AssetRef.self, from: Data(json(hash, file).utf8)) }

    private func until(_ done: () -> Bool) async {
        for _ in 0..<1000 where !done() { try? await Task.sleep(for: .milliseconds(10)) }
    }

    /// The whole way: the host does not answer, then it does.
    func testTheAudioGoesOnlyOnceTheHostHasIt() async throws {
        let chat = draft()
        let (_, queue, file) = try recorded(in: chat)
        queue.start(store: away, filename: file.filename, mime: file.mime, data: file.data)
        XCTAssertTrue(isOnDisk, "on its way")
        await until { queue.items.first?.failed != nil }
        XCTAssertNotNil(queue.items.first?.failed)
        XCTAssertTrue(isOnDisk, "its upload failed")
        XCTAssertTrue(offered(in: chat))

        let host = try LoopbackHost(answer: json("h", voiceFile))
        defer { host.stop() }
        queue.retry(store: FondationStoreViewModel(baseURL: try await host.start()), id: try XCTUnwrap(queue.items.first?.id))
        await until { queue.items.isEmpty }
        XCTAssertEqual(queue.files.map(\.filename), [voiceFile])
        XCTAssertFalse(isOnDisk, "the host has it")
        XCTAssertFalse(offered(in: chat))
    }

    /// Its draft holds it once the file picked before has arrived: a kill until then loses neither.
    func testTheAudioWaitsForItsPlaceInTheDraft() throws {
        let chat = draft()
        let (_, queue, file) = try recorded(in: chat)
        let photo = queue.add(filename: "a.png", mime: "image/png", data: Data())
        let voice = queue.add(filename: file.filename, mime: file.mime, data: file.data)
        queue.finish(voice, ref: try ref("h", voiceFile))
        XCTAssertTrue(isOnDisk, "the draft does not have it yet")
        queue.finish(photo, ref: try ref("a", "a.png"))
        XCTAssertEqual(ComposerDraftStore.shared.draft(chat)?.attachments.map(\.filename), ["a.png", voiceFile])
        XCTAssertFalse(isOnDisk)
    }

    /// The project of a new chat changes during the upload: the recording is kept for the new draft.
    func testTheAudioFollowsItsFilesToAnotherDraft() throws {
        let first = draft(), second = draft()
        let (audio, queue, file) = try recorded(in: first)
        let voice = queue.add(filename: file.filename, mime: file.mime, data: file.data)
        let other = MobileScreensUploadQueue(draft: second, audio: audio)
        queue.move(to: other)
        XCTAssertTrue(isOnDisk)
        XCTAssertTrue(offered(in: second))
        XCTAssertFalse(offered(in: first))
        other.finish(voice, ref: try ref("h", voiceFile))
        XCTAssertFalse(isOnDisk)
    }

    /// The person removed the chip of a file that has arrived.
    func testTheAudioOfARemovedChipGoes() throws {
        let (_, queue, file) = try recorded(in: draft())
        _ = queue.add(filename: "a.png", mime: "image/png", data: Data())
        let voice = queue.add(filename: file.filename, mime: file.mime, data: file.data)
        let arrived = try ref("h", voiceFile)
        queue.finish(voice, ref: arrived)
        XCTAssertTrue(isOnDisk)
        queue.remove(arrived)
        XCTAssertFalse(isOnDisk)
    }
}
