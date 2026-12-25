import FondationKit
import XCTest
@testable import FondationMobile

/// Images join the draft in the order they were picked, whichever upload ends first (issue #25).
@MainActor
final class UploadOrderTests: XCTestCase {
    private let draft = "thr_test_order"

    override func tearDown() async throws { ComposerDraftStore.shared.save(draft, .init(text: "")) }

    private func ref(_ name: String) throws -> AssetRef {
        try JSONDecoder().decode(AssetRef.self, from: Data(#"{"hash_blake3":"\#(name)","filename":"\#(name)","mime":"image/png","size_bytes":1}"#.utf8))
    }

    func testAnUploadThatEndsFirstWaitsForTheOnesPickedBefore() throws {
        let q = MobileScreensUploadQueue(draft: draft)
        let a = q.add(filename: "a", mime: "image/png", data: Data()), b = q.add(filename: "b", mime: "image/png", data: Data())
        q.finish(b, ref: try ref("b"))
        XCTAssertEqual(q.files, [])
        XCTAssertEqual(q.items.count, 2)
        q.finish(a, ref: try ref("a"))
        XCTAssertEqual(q.files.map(\.filename), ["a", "b"])
        XCTAssertTrue(q.items.isEmpty)
    }

    func testAFailedOrRemovedUploadHoldsNobodyBack() throws {
        let q = MobileScreensUploadQueue(draft: draft)
        let ids = ["a", "b", "c", "d"].map { q.add(filename: $0, mime: "image/png", data: Data()) }
        q.finish(ids[1], ref: try ref("b"))
        q.fail(ids[0], "no network")
        XCTAssertEqual(q.files.map(\.filename), ["b"])
        q.finish(ids[3], ref: try ref("d"))
        q.remove(ids[2])
        XCTAssertEqual(q.files.map(\.filename), ["b", "d"])
        XCTAssertEqual(q.items.map(\.filename), ["a"])
    }
}
