import XCTest
import FondationKit
@testable import FondationMobile

/// Issue #10: a composer dictates into its own draft, and only that composer shows the recording bar.
final class MobileVoiceKeyTests: XCTestCase {
    /// Another project picked in a new chat: the photo and the take in progress stay with the text (#16).
    @MainActor func testTheDraftOfANewChatFollowsItsProject() throws {
        let file = try JSONDecoder().decode(AssetRef.self, from: Data(#"{"hash_blake3":"h","filename":"a.png","mime":"image/png","size_bytes":1}"#.utf8))
        let voice = MSGlobalVoice.shared, a = MobileVoiceKey.draft("prj_a"), b = MobileVoiceKey.draft("prj_b")
        defer {
            voice.ownerKey = nil; voice.live = [:]
            for p in ["prj_a", "prj_b"] {
                MobilePendingTasks.shared.saveDraft(projectId: p, text: "")
                ComposerDraftStore.shared.save(MobileVoiceKey.draft(p), .init(text: ""))
            }
        }
        MobilePendingTasks.shared.saveDraft(projectId: "prj_a", text: "typed")
        ComposerDraftStore.shared.save(a, .init(text: "", attachments: [file]))
        voice.ownerKey = a
        voice.live[a] = "spoken words"
        MobileVoiceKey.moveDraft(from: "prj_a", to: "prj_b", text: "typed spoken words", files: [file])
        XCTAssertNil(MobilePendingTasks.shared.draftText(projectId: "prj_a"))
        XCTAssertEqual(MobilePendingTasks.shared.draftText(projectId: "prj_b"), "typed")
        XCTAssertNil(ComposerDraftStore.shared.draft(a))
        XCTAssertEqual(ComposerDraftStore.shared.draft(b)?.attachments, [file])
        XCTAssertEqual(voice.ownerKey, b)
        XCTAssertEqual(voice.live[b], "spoken words")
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
