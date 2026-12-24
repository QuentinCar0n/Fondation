import XCTest
@testable import FondationMobile

/// Issue #10: a composer dictates into its own draft, and only that composer shows the recording bar.
final class MobileVoiceKeyTests: XCTestCase {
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
