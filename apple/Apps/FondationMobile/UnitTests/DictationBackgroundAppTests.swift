import XCTest
import FondationKit
@testable import FondationMobile

/// Background dictation on the app side (#19): the Live Activity bridge works with no scene, a Stop on a
/// process with no take seals the take left by a kill, and the Live Activity link is routed.
@MainActor
final class DictationBackgroundAppTests: XCTestCase {
    func testLiveActivityBridgeIsReadyWithoutAScene() {
        MSDictationLaunch.install()
        XCTAssertNotNil(FondationDictationBridge.handler)
    }

    func testStopOnAColdProcessSealsTheKilledTake() throws {
        MSDictationLaunch.install()
        let journal = MSDictationLive.shared.journal
        // A take "killed" mid-recording: manifest still `recording`, audio on disk.
        var rec = DictationRecording(originKey: "thread-x", originLabel: "Test", language: .en)
        rec.seconds = 1
        let folder = journal.root.appendingPathComponent(rec.id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { journal.remove(rec.id) }
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        try enc.encode(rec).write(to: folder.appendingPathComponent("manifest.json"))
        try Data(count: 16_000 * 2).write(to: folder.appendingPathComponent("part-0000.pcm"))
        XCTAssertEqual(journal.recording(rec.id)?.state, .recording)

        XCTAssertEqual(MobileDictation.shared.session.phase, .idle)
        _ = FondationDictationBridge.handler?(.stop)

        let r = try XCTUnwrap(journal.recording(rec.id))
        XCTAssertEqual(r.state, .stopped)
        XCTAssertTrue(journal.recoveryPlan().transcribe.contains(rec.id))
    }

    func testDictationLinkIsHandled() throws {
        XCTAssertTrue(MobileAppShortcuts.open(try XCTUnwrap(URL(string: "fondation://dictation"))))
    }

    func testMakeIssuesIsOfferedForThreadsOnly() {
        let live = MSDictationLive.shared
        live.offerIssues(marked: "[00:00] It crashes.", key: "draft:p1", label: "New thread")
        XCTAssertNil(live.issuesOffer)
        live.offerIssues(marked: "[00:00] It crashes.", key: "thread-1", label: "Bug bash")
        XCTAssertEqual(live.issuesOffer?.threadId, "thread-1")
        live.willStart()
        XCTAssertNil(live.issuesOffer)
    }
}
