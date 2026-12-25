import FondationKit
import XCTest
import FondationKit
@testable import FondationMobile

/// Issue #10: a composer dictates into its own draft, and only that composer shows the recording bar.
final class MobileVoiceKeyTests: XCTestCase {
    /// Another project picked in a new chat: the photo and the take in progress stay with the text (#16). Its live words
    /// are written once there, and what was typed after them stays (#18).
    @MainActor func testTheDraftOfANewChatFollowsItsProject() throws {
        let file = try JSONDecoder().decode(AssetRef.self, from: Data(#"{"hash_blake3":"h","filename":"a.png","mime":"image/png","size_bytes":1}"#.utf8))
        let voice = MSGlobalVoice(), composer = UUID(), a = MobileVoiceKey.draft("prj_a"), b = MobileVoiceKey.draft("prj_b")
        defer {
            for p in ["prj_a", "prj_b"] {
                MobilePendingTasks.shared.saveDraft(projectId: p, text: "")
                ComposerDraftStore.shared.save(MobileVoiceKey.draft(p), .init(text: ""))
            }
        }
        MobilePendingTasks.shared.saveDraft(projectId: "prj_a", text: "typed")
        ComposerDraftStore.shared.save(a, .init(text: "", attachments: [file]))
        XCTAssertTrue(voice.claim(a, label: "New chat", phase: .idle))
        var field = voice.show(a, in: composer, "typed") {}
        voice.setLive("spoken")
        field = try XCTUnwrap(voice.fill(a, field, by: composer)) + " and more"

        let moved = MobileVoiceKey.moveDraft(from: "prj_a", to: "prj_b", text: field, files: [file], by: composer, voice: voice)
        XCTAssertNil(MobilePendingTasks.shared.draftText(projectId: "prj_a"))
        XCTAssertEqual(MobilePendingTasks.shared.draftText(projectId: "prj_b"), moved)
        XCTAssertFalse(moved.contains("spoken"), "words that can still change are kept")
        XCTAssertNil(ComposerDraftStore.shared.draft(a))
        XCTAssertEqual(ComposerDraftStore.shared.draft(b)?.attachments, [file])
        XCTAssertEqual(voice.ownerKey, b)

        field = voice.show(b, in: composer, moved) {}
        XCTAssertEqual(field, "typed spoken and more")
        voice.setLive("spoken words")
        XCTAssertEqual(voice.fill(b, field, by: composer), "typed spoken words and more")
    }

    /// Nothing written yet: the text the other project kept comes back, as before (#16).
    @MainActor func testAnEmptyNewChatTakesTheTextOfTheProjectPicked() {
        defer { MobilePendingTasks.shared.saveDraft(projectId: "prj_b", text: "") }
        MobilePendingTasks.shared.saveDraft(projectId: "prj_b", text: "kept there")
        XCTAssertEqual(MobileVoiceKey.moveDraft(from: "prj_a", to: "prj_b", text: "", files: [], by: UUID(), voice: MSGlobalVoice()), "kept there")
    }

    /// The microphone opens before the engine is ready: the recording row shows from the tap on, until a stop (#18).
    func testATakeListensFromTheTapOn() {
        XCTAssertTrue(MobileVoiceKey.listens(.preparing, stopAsked: false))
        XCTAssertTrue(MobileVoiceKey.listens(.recording, stopAsked: false))
        XCTAssertFalse(MobileVoiceKey.listens(.preparing, stopAsked: true))
        XCTAssertFalse(MobileVoiceKey.listens(.finishing, stopAsked: false))
        XCTAssertFalse(MobileVoiceKey.listens(.idle, stopAsked: false))
    }

    func testTheScreenOfAThreadIsThatThread() {
        XCTAssertEqual(MobileVoiceKey.key(embeddedThreadId: "thr_a", openThreadId: "thr_b", projectId: "prj"), "thr_a")
    }

    func testTheThreadOpenInPlaceIsUsedWithoutAnEmbeddedOne() {
        XCTAssertEqual(MobileVoiceKey.key(embeddedThreadId: nil, openThreadId: "thr_b", projectId: "prj"), "thr_b")
    }

    /// The home has no open thread, even while the store still holds the last one.
    func testTheHomeIsItsDraft() {
        XCTAssertEqual(MobileVoiceKey.key(embeddedThreadId: nil, openThreadId: nil, projectId: nil), "draft:")
        XCTAssertEqual(MobileVoiceKey.key(embeddedThreadId: nil, openThreadId: nil, projectId: "prj"), "draft:prj")
    }

    func testOnlyTheOwnerShowsTheBar() {
        XCTAssertTrue(MobileVoiceKey.showsBar(key: "draft:", owner: "draft:", recording: true))
        XCTAssertFalse(MobileVoiceKey.showsBar(key: "thr_a", owner: "draft:", recording: true))
        XCTAssertFalse(MobileVoiceKey.showsBar(key: "draft:", owner: "draft:", recording: false))
        XCTAssertFalse(MobileVoiceKey.showsBar(key: "draft:", owner: nil, recording: true))
    }
}
